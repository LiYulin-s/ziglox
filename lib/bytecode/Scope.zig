//! Compile-time lexical frame: local registers, upvalue capture chain,
//! bytecode buffer, and jump-target patching.
//!
//! All lexical names are compared by `Symbol` ID (`u32 == u32`), with `null`
//! representing unnamed receiver slots.

const std = @import("std");
const Symbols = @import("../Symbols.zig");
const bytecode = @import("bytecode.zig");

const Symbol = bytecode.Symbol;
const Register = bytecode.Register;
const Bytecode = bytecode.Bytecode;

const Scope = @This();

pub const Kind = enum { script, eval, instance_eval, class_eval, function, method, initializer };

/// How a closure binds one slot of its enclosing frame.
pub const UpvalueDesc = struct {
    /// Register (parent frame local) or upvalue index it copies.
    slot: u32,
    /// True copies a parent local register; false copies a parent upvalue.
    parent_local: bool,
};

pub const Local = struct {
    name: ?Symbol,
    reg: Register,
    depth: u32,
    initialized: bool = true,
    captured: bool = false,
};

pub const Resolution = union(enum) {
    local: Register,
    upvalue: u32,
    global: Symbol,
};

pub const Error = error{
    RedeclaredName,
    UseLocalInInitializer,
    ThisOutsideMethod,
    NoSuperclass,
} || std.mem.Allocator.Error;

kind: Kind,
/// Enclosing compile-time frame; lives on the compile call stack.
parent: ?*Scope = null,
locals: std.ArrayList(Local) = .empty,
upvalues: std.ArrayList(UpvalueDesc) = .empty,
code: std.ArrayList(Bytecode) = .empty,
/// First free register; locals and live temps sit below it.
used: Register = 1,
scope_depth: u32 = 0,

pub fn deinit(self: *Scope, gpa: std.mem.Allocator) void {
    self.locals.deinit(gpa);
    self.upvalues.deinit(gpa);
    self.code.deinit(gpa);
}

pub fn isGlobal(self: *const Scope) bool {
    return self.parent == null and self.scope_depth == 0 and (self.kind == .script or self.kind == .eval);
}

pub fn emit(self: *Scope, gpa: std.mem.Allocator, op: Bytecode) std.mem.Allocator.Error!void {
    try self.code.append(gpa, op);
}

pub fn here(self: *const Scope) u32 {
    return @intCast(self.code.items.len);
}

/// Emits a placeholder jump; returns its index for `patchJump`.
pub fn emitJump(self: *Scope, gpa: std.mem.Allocator, op: Bytecode) std.mem.Allocator.Error!u32 {
    const index = self.here();
    try self.emit(gpa, op);
    return index;
}

pub fn patchJump(self: *Scope, index: u32) void {
    const target = self.here();
    switch (self.code.items[index]) {
        .jump => |*t| t.* = target,
        .jump_if_false => |*j| j.target = target,
        else => unreachable,
    }
}

/// Pops locals whose registers are at or above `mark`, emitting one
/// `close_upvalues` when a popped local was captured.
pub fn popLocals(self: *Scope, gpa: std.mem.Allocator, mark: Register) std.mem.Allocator.Error!void {
    var captured = false;
    while (self.locals.items.len > 0) {
        const last = self.locals.items[self.locals.items.len - 1];
        if (last.reg < mark) break;
        captured = captured or last.captured;
        _ = self.locals.pop();
    }
    if (captured) try self.emit(gpa, .{ .close_upvalues = mark });
    self.used = mark;
}

/// Reserves a register for a local `sym`. Call `markInitialized` once its
/// initializer finishes so reading a local in its own initializer is rejected.
pub fn declare(self: *Scope, gpa: std.mem.Allocator, sym: Symbol, initialized: bool) Error!?Register {
    if (self.isGlobal()) return null;
    for (self.locals.items) |l| {
        if (l.depth == self.scope_depth and l.name == sym)
            return error.RedeclaredName;
    }
    const reg = self.used;
    self.used += 1;
    try self.locals.append(gpa, .{
        .name = sym,
        .reg = reg,
        .depth = self.scope_depth,
        .initialized = initialized,
    });
    return reg;
}

pub fn markInitialized(self: *Scope) void {
    self.locals.items[self.locals.items.len - 1].initialized = true;
}

/// Declares a compiler-owned slot (`this`, `super`, or `null` for an unnamed receiver).
pub fn declareSynthetic(self: *Scope, gpa: std.mem.Allocator, sym: ?Symbol, reg: Register) std.mem.Allocator.Error!void {
    try self.locals.append(gpa, .{ .name = sym, .reg = reg, .depth = self.scope_depth });
}

pub fn resolveLocal(self: *const Scope, sym: Symbol) ?usize {
    var i = self.locals.items.len;
    while (i > 0) {
        i -= 1;
        if (self.locals.items[i].name == sym) return i;
    }
    return null;
}

fn addUpvalue(self: *Scope, gpa: std.mem.Allocator, slot: u32, parent_local: bool) std.mem.Allocator.Error!u32 {
    for (self.upvalues.items, 0..) |u, i| {
        if (u.slot == slot and u.parent_local == parent_local) return @intCast(i);
    }
    const index: u32 = @intCast(self.upvalues.items.len);
    try self.upvalues.append(gpa, .{ .slot = slot, .parent_local = parent_local });
    return index;
}

pub fn resolveUpvalue(self: *Scope, gpa: std.mem.Allocator, sym: Symbol) std.mem.Allocator.Error!?u32 {
    const parent = self.parent orelse return null;
    if (parent.resolveLocal(sym)) |i| {
        parent.locals.items[i].captured = true;
        return try self.addUpvalue(gpa, parent.locals.items[i].reg, true);
    }
    if (try parent.resolveUpvalue(gpa, sym)) |upv|
        return try self.addUpvalue(gpa, upv, false);
    return null;
}

pub fn resolveName(self: *Scope, gpa: std.mem.Allocator, sym: Symbol) Error!Resolution {
    if (self.resolveLocal(sym)) |i| {
        if (!self.locals.items[i].initialized) return error.UseLocalInInitializer;
        return .{ .local = self.locals.items[i].reg };
    }
    if (try self.resolveUpvalue(gpa, sym)) |index| return .{ .upvalue = index };
    return .{ .global = sym };
}

/// Resolves `this`; error outside a method or method-nesting function.
pub fn resolveThis(self: *Scope, gpa: std.mem.Allocator) Error!Resolution {
    const sym_this = Symbols.wellKnown(.this);
    if (self.resolveLocal(sym_this)) |i| return .{ .local = self.locals.items[i].reg };
    if (try self.resolveUpvalue(gpa, sym_this)) |index| return .{ .upvalue = index };
    return error.ThisOutsideMethod;
}

/// Resolves `super`; error outside a subclass method.
pub fn resolveSuper(self: *Scope, gpa: std.mem.Allocator) Error!Resolution {
    const sym_super = Symbols.wellKnown(.super);
    if (self.resolveLocal(sym_super)) |i| return .{ .local = self.locals.items[i].reg };
    if (try self.resolveUpvalue(gpa, sym_super)) |index| return .{ .upvalue = index };
    return error.NoSuperclass;
}
