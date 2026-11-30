//! AST to register-bytecode compiler for the message-send Lox.
//!
//! Calling conventions:
//! - Every expression is a send. `expr.name` / `expr.name = v` send the
//!   getter/setter overload selectors spelled `getter_prefix`/`setter_prefix`
//!   ++ name; `expr.name(args)` sends the plain method symbol `name`;
//!   `f(args)` sends the symbol "call" to the callee value.
//! - `print e` compiles to `send "call"` on the global named "print".
//! - `super.m(args)` compiles to `send_super` with plain selector `m`;
//!   bare `super.m` compiles to `send_super` with getter selector `.m`.
//!
//! Register discipline: `used` is a watermark — registers below it are live.
//! Locals hold registers for their scope; expression temporaries are always
//! allocated above `used` and freed by restoring the watermark.
//!
//! `gpa` should be an arena: constant/symbol spellings borrow parser bytes
//! and `Artifact` slices are freed together, not individually.

const std = @import("std");
const parse = @import("../parse.zig");
const Symbols = @import("../Symbols.zig");
const bytecode = @import("bytecode.zig");

const ast = parse.ast;
const Symbol = bytecode.Symbol;
const Register = bytecode.Register;
const Bytecode = bytecode.Bytecode;
const Send = bytecode.Send;

const Compiler = @This();

gpa: std.mem.Allocator,
symbols: *Symbols,
/// Shared constant pool; `load_const` indexes it.
constants: std.ArrayList(Constant) = .empty,
/// Shared function table; `make_closure` indexes it. Element 0 is the script.
functions: std.ArrayList(Function) = .empty,

pub const Constant = union(enum) {
    number: f64,
    /// Borrowed parser bytes; must outlive the artifact.
    string: []const u8,
    nil,
    boolean: bool,
};

/// How the closure binds one slot of its enclosing frame.
pub const UpvalueDesc = struct {
    /// Register (parent frame local) or upvalue index it copies.
    slot: u32,
    /// True copies a parent local register; false copies a parent upvalue.
    parent_local: bool,
};

pub const Function = struct {
    /// Function or method name (borrows parser/source bytes).
    name: []const u8,
    /// Parameter count; registers 1..arity hold them at entry, R0 the receiver.
    arity: u32,
    upvalues: []const UpvalueDesc,
    code: []const Bytecode,
};

/// Owning compile result; everything indexes into it.
pub const Artifact = struct {
    /// Script-frame instructions.
    code: []const Bytecode,
    constants: []const Constant,
    /// Nested functions in closure-creation order; `make_closure.function`.
    functions: []const Function,

    pub fn deinit(self: *Artifact, gpa: std.mem.Allocator) void {
        gpa.free(self.code);
        gpa.free(self.constants);
        for (self.functions) |f| {
            gpa.free(f.upvalues);
            gpa.free(f.code);
        }
        gpa.free(self.functions);
    }
};

pub const Error = error{
    RedeclaredName,
    UseLocalInInitializer,
    ReturnAtTopLevel,
    InheritSelf,
    TooManyArguments,
    TooManyParameters,
    ThisOutsideMethod,
    NoSuperclass,
    InitReturnsValue,
} || std.mem.Allocator.Error;

/// Compiles `stmts` as the script frame; builtins in `symbols` must be loaded.
pub fn compile(gpa: std.mem.Allocator, stmts: []const ast.Stmt, symbols: *Symbols) Error!Artifact {
    var compiler: Compiler = .{ .gpa = gpa, .symbols = symbols };
    errdefer {
        for (compiler.functions.items) |f| {
            gpa.free(f.upvalues);
            gpa.free(f.code);
        }
        compiler.functions.deinit(gpa);
        compiler.constants.deinit(gpa);
    }

    var frame: Frame = .{ .kind = .script };
    const code = try compileBody(&compiler, &frame, stmts);
    errdefer gpa.free(code);

    return .{
        .code = code,
        .constants = try compiler.constants.toOwnedSlice(gpa),
        .functions = try compiler.functions.toOwnedSlice(gpa),
    };
}

const FrameKind = enum { script, function, method, initializer };

const Frame = struct {
    kind: FrameKind,
    /// Enclosing compile-time frame; lives on the compile call stack.
    parent: ?*Frame = null,
    locals: std.ArrayList(Local) = .empty,
    upvalues: std.ArrayList(UpvalueDesc) = .empty,
    code: std.ArrayList(Bytecode) = .empty,
    /// First free register; locals and live temps sit below it.
    used: Register = 1,
    scope_depth: u32 = 0,
};

const Local = struct {
    name: []const u8,
    reg: Register,
    depth: u32,
    initialized: bool = true,
    captured: bool = false,
};

const Resolution = union(enum) {
    local: Register,
    upvalue: u32,
    global: Symbol,
};

fn deinitFrame(f: *Frame, gpa: std.mem.Allocator) void {
    f.locals.deinit(gpa);
    f.upvalues.deinit(gpa);
    f.code.deinit(gpa);
}

fn isGlobal(f: *const Frame) bool {
    return f.parent == null and f.scope_depth == 0;
}

fn emit(c: *Compiler, f: *Frame, op: Bytecode) Error!void {
    try f.code.append(c.gpa, op);
}

fn here(f: *const Frame) u32 {
    return @intCast(f.code.items.len);
}

/// Emits a placeholder jump; returns its index for `patchJump`.
fn emitJump(c: *Compiler, f: *Frame, op: Bytecode) Error!u32 {
    const index = here(f);
    try emit(c, f, op);
    return index;
}

fn patchJump(f: *Frame, index: u32) void {
    const target = here(f);
    switch (f.code.items[index]) {
        .jump => |*t| t.* = target,
        .jump_if_false => |*j| j.target = target,
        else => unreachable,
    }
}

/// Pops locals whose registers are at or above `mark`, emitting one
/// `close_upvalues` when a popped local was captured.
fn popLocals(c: *Compiler, f: *Frame, mark: Register) Error!void {
    var captured = false;
    while (f.locals.items.len > 0) {
        const last = f.locals.items[f.locals.items.len - 1];
        if (last.reg < mark) break;
        captured = captured or last.captured;
        _ = f.locals.pop();
    }
    if (captured) try emit(c, f, .{ .close_upvalues = mark });
    f.used = mark;
}

/// Reserves a register for a local `name`. Call `markInitialized` once its
/// initializer finishes so reading a local in its own initializer is rejected.
fn declare(c: *Compiler, f: *Frame, name: []const u8, initialized: bool) Error!?Register {
    if (isGlobal(f)) return null;
    for (f.locals.items) |l| {
        if (l.depth == f.scope_depth and std.mem.eql(u8, l.name, name))
            return error.RedeclaredName;
    }
    const reg = f.used;
    f.used += 1;
    try f.locals.append(c.gpa, .{
        .name = name,
        .reg = reg,
        .depth = f.scope_depth,
        .initialized = initialized,
    });
    return reg;
}

fn markInitialized(f: *Frame) void {
    f.locals.items[f.locals.items.len - 1].initialized = true;
}

/// Declares a local without a redeclaration check; for compiler-owned slots
/// like `super` whose spellings users cannot write.
fn declareSynthetic(c: *Compiler, f: *Frame, name: []const u8, reg: Register) Error!void {
    try f.locals.append(c.gpa, .{ .name = name, .reg = reg, .depth = f.scope_depth });
}

fn resolveLocal(f: *const Frame, name: []const u8) ?usize {
    var i = f.locals.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, f.locals.items[i].name, name)) return i;
    }
    return null;
}

fn addUpvalue(c: *Compiler, f: *Frame, slot: u32, parent_local: bool) Error!u32 {
    for (f.upvalues.items, 0..) |u, i| {
        if (u.slot == slot and u.parent_local == parent_local) return @intCast(i);
    }
    const index: u32 = @intCast(f.upvalues.items.len);
    try f.upvalues.append(c.gpa, .{ .slot = slot, .parent_local = parent_local });
    return index;
}

fn resolveUpvalue(c: *Compiler, f: *Frame, name: []const u8) Error!?u32 {
    const parent = f.parent orelse return null;
    if (resolveLocal(parent, name)) |i| {
        parent.locals.items[i].captured = true;
        return try addUpvalue(c, f, parent.locals.items[i].reg, true);
    }
    if (try resolveUpvalue(c, parent, name)) |upv|
        return try addUpvalue(c, f, upv, false);
    return null;
}

fn resolveName(c: *Compiler, f: *Frame, name: []const u8) Error!Resolution {
    if (resolveLocal(f, name)) |i| {
        if (!f.locals.items[i].initialized) return error.UseLocalInInitializer;
        return .{ .local = f.locals.items[i].reg };
    }
    if (try resolveUpvalue(c, f, name)) |index| return .{ .upvalue = index };
    return .{ .global = try c.symbols.intern(c.gpa, name) };
}

/// Resolves `this`; error outside a method or method-nesting function.
fn resolveThis(c: *Compiler, f: *Frame) Error!Resolution {
    if (resolveLocal(f, "this")) |i| return .{ .local = f.locals.items[i].reg };
    if (try resolveUpvalue(c, f, "this")) |index| return .{ .upvalue = index };
    return error.ThisOutsideMethod;
}

/// Resolves the synthetic `super` local; error with no enclosing superclass.
fn resolveSuper(c: *Compiler, f: *Frame) Error!Resolution {
    if (resolveLocal(f, "super")) |i| return .{ .local = f.locals.items[i].reg };
    if (try resolveUpvalue(c, f, "super")) |index| return .{ .upvalue = index };
    return error.NoSuperclass;
}

fn intern(c: *Compiler, bytes: []const u8) Error!Symbol {
    return c.symbols.intern(c.gpa, bytes);
}

/// Interns the getter/setter overload spelling `prefix ++ name`. The bytes
/// are gpa-owned; `gpa` must live as long as the symbol pool borrows them.
fn internOverload(c: *Compiler, prefix: []const u8, name: []const u8) Error!Symbol {
    return c.symbols.intern(c.gpa, try Symbols.overloadSpelling(c.gpa, prefix, name));
}

fn builtin(b: Symbols.Builtin) Symbol {
    return @backingInt(b);
}

fn constEql(a: Constant, b: Constant) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .number => |n| n == b.number,
        .string => |s| std.mem.eql(u8, s, b.string),
        .nil => true,
        .boolean => |v| v == b.boolean,
    };
}

fn addConst(c: *Compiler, value: Constant) Error!u32 {
    for (c.constants.items, 0..) |existing, i| {
        if (constEql(existing, value)) return @intCast(i);
    }
    const index: u32 = @intCast(c.constants.items.len);
    try c.constants.append(c.gpa, value);
    return index;
}

fn loadConstInto(c: *Compiler, f: *Frame, dst: Register, value: Constant) Error!void {
    try emit(c, f, .{ .load_const = .{ .dst = dst, .index = try addConst(c, value) } });
}

fn moveResolutionInto(c: *Compiler, f: *Frame, dst: Register, res: Resolution) Error!void {
    switch (res) {
        .local => |reg| try emit(c, f, .{ .move = .{ .dst = dst, .src = reg } }),
        .upvalue => |index| try emit(c, f, .{ .get_upvalue = .{ .dst = dst, .index = index } }),
        .global => |name| try emit(c, f, .{ .get_global = .{ .dst = dst, .name = name } }),
    }
}

/// Emits the frame's trailing return: `this` for initializers, else nil.
/// `close_upvalues 0` precedes it unconditionally; with no open upvalues it
/// is a no-op, and depth-0 captured locals have no scope end to close them.
fn emitReturn(c: *Compiler, f: *Frame, reg: ?Register) Error!void {
    try emit(c, f, .{ .close_upvalues = 0 });
    if (reg) |r| return emit(c, f, .{ .ret = r });
    switch (f.kind) {
        .initializer => try emit(c, f, .{ .ret = 0 }),
        else => {
            try loadConstInto(c, f, f.used, .nil);
            try emit(c, f, .{ .ret = f.used });
        },
    }
}

/// Compiles a statement list as frame `f`, leaving its instructions in
/// `f.code` is not the contract — returns the owned slice including the
/// trailing return.
fn compileBody(c: *Compiler, f: *Frame, stmts: []const ast.Stmt) Error![]Bytecode {
    for (stmts) |stmt| try compileStmt(c, f, stmt);
    try emitReturn(c, f, null);
    return f.code.toOwnedSlice(c.gpa);
}

/// Compiles a named function/method as a child frame and appends it to the
/// shared function table, returning its index. `kind` `.method`/`.initializer`
/// binds `this` at R0; parameters take R1 onward.
fn compileFunction(c: *Compiler, parent: *Frame, fun: ast.Function, kind: FrameKind) Error!u32 {
    if (fun.parameters.len > 255) return error.TooManyParameters;
    var f: Frame = .{ .kind = kind, .parent = parent };
    defer deinitFrame(&f, c.gpa);

    try declareSynthetic(c, &f, if (kind == .method or kind == .initializer) "this" else "", 0);
    for (fun.parameters, 1..) |param, i| {
        if (resolveLocal(&f, param) != null) return error.RedeclaredName;
        try f.locals.append(c.gpa, .{ .name = param, .reg = @intCast(i), .depth = 0 });
    }
    f.used = @intCast(fun.parameters.len + 1);

    const code = try compileBody(c, &f, fun.body);
    errdefer c.gpa.free(code);
    const upvalues = try f.upvalues.toOwnedSlice(c.gpa);
    errdefer c.gpa.free(upvalues);

    const index: u32 = @intCast(c.functions.items.len);
    try c.functions.append(c.gpa, .{
        .name = fun.name,
        .arity = @intCast(fun.parameters.len),
        .upvalues = upvalues,
        .code = code,
    });
    return index;
}

/// Emits `make_closure` + the binding write for a function declared in `f`.
fn compileFunDecl(c: *Compiler, f: *Frame, fun: ast.Function) Error!void {
    if (isGlobal(f)) {
        const dst = f.used;
        f.used += 1;
        defer f.used -= 1;
        const index = try compileFunction(c, f, fun, .function);
        try emit(c, f, .{ .make_closure = .{ .dst = dst, .function = index } });
        try emit(c, f, .{ .define_global = .{ .name = try intern(c, fun.name), .src = dst } });
        return;
    }
    // Bind the name before compiling the body: the closure captures its own
    // slot so `fun f() { f(); }` recurses through an upvalue.
    const reg = (try declare(c, f, fun.name, true)).?;
    const index = try compileFunction(c, f, fun, .function);
    try emit(c, f, .{ .make_closure = .{ .dst = reg, .function = index } });
}

fn compileBlock(c: *Compiler, f: *Frame, stmts: []const ast.Stmt) Error!void {
    const mark = f.used;
    f.scope_depth += 1;
    for (stmts) |stmt| try compileStmt(c, f, stmt);
    f.scope_depth -= 1;
    try popLocals(c, f, mark);
}

fn compileStmt(c: *Compiler, f: *Frame, stmt: ast.Stmt) Error!void {
    switch (stmt) {
        .expression => |e| {
            const dst = f.used;
            f.used += 1;
            try compileExprInto(c, f, e, dst);
            f.used -= 1;
        },
        .print => |e| {
            const mark = f.used;
            f.used += 2;
            try emit(c, f, .{ .get_global = .{ .dst = mark, .name = try intern(c, "print") } });
            try compileExprInto(c, f, e, mark + 1);
            try emit(c, f, .{ .send = .{ .dst = mark, .base = mark, .message = try intern(c, "call"), .argc = 1 } });
            f.used = mark;
        },
        .var_decl => |v| {
            if (try declare(c, f, v.name, false)) |reg| {
                if (v.initializer) |e| {
                    try compileExprInto(c, f, e, reg);
                } else {
                    try loadConstInto(c, f, reg, .nil);
                }
                markInitialized(f);
            } else {
                const dst = f.used;
                f.used += 1;
                if (v.initializer) |e| {
                    try compileExprInto(c, f, e, dst);
                } else {
                    try loadConstInto(c, f, dst, .nil);
                }
                try emit(c, f, .{ .define_global = .{ .name = try intern(c, v.name), .src = dst } });
                f.used -= 1;
            }
        },
        .function => |fun| try compileFunDecl(c, f, fun),
        .class => |cls| try compileClass(c, f, cls),
        .block => |stmts| try compileBlock(c, f, stmts),
        .if_stmt => |if_stmt| {
            const cond = f.used;
            f.used += 1;
            try compileExprInto(c, f, if_stmt.condition, cond);
            f.used -= 1;
            const else_jump = try emitJump(c, f, .{ .jump_if_false = .{ .cond = cond, .target = 0 } });
            try compileStmt(c, f, if_stmt.then_branch.*);
            if (if_stmt.else_branch) |eb| {
                const end_jump = try emitJump(c, f, .{ .jump = 0 });
                patchJump(f, else_jump);
                try compileStmt(c, f, eb.*);
                patchJump(f, end_jump);
            } else {
                patchJump(f, else_jump);
            }
        },
        .while_stmt => |w| {
            const top = here(f);
            const cond = f.used;
            f.used += 1;
            try compileExprInto(c, f, w.condition, cond);
            f.used -= 1;
            const exit_jump = try emitJump(c, f, .{ .jump_if_false = .{ .cond = cond, .target = 0 } });
            try compileStmt(c, f, w.body.*);
            try emit(c, f, .{ .jump = top });
            patchJump(f, exit_jump);
        },
        .return_stmt => |e| {
            switch (f.kind) {
                .script => return error.ReturnAtTopLevel,
                .initializer => if (e != null) return error.InitReturnsValue,
                else => {},
            }
            if (e) |value| {
                const dst = f.used;
                f.used += 1;
                try compileExprInto(c, f, value, dst);
                try emitReturn(c, f, dst);
            } else {
                try emitReturn(c, f, null);
            }
        },
    }
}

fn compileClass(c: *Compiler, f: *Frame, cls: ast.Class) Error!void {
    if (cls.superclass) |se| {
        if (se.* == .variable and std.mem.eql(u8, se.variable, cls.name)) {
            return error.InheritSelf;
        }
    }

    const mark = f.used;
    // Local classes reserve their local register first so `super` sits strictly
    // above it and popping `super` never reclaims the class's local register.
    const class_local = try declare(c, f, cls.name, true);
    const class_value = class_local orelse blk: {
        const reg = f.used;
        f.used += 1;
        break :blk reg;
    };

    var super_reg: ?Register = null;
    if (cls.superclass) |se| {
        super_reg = f.used;
        f.used += 1;
        try compileExprInto(c, f, se, super_reg.?);
        try declareSynthetic(c, f, "super", super_reg.?);
    }

    try emit(c, f, .{ .make_class = .{
        .dst = class_value,
        .name = try intern(c, cls.name),
        .superclass = super_reg,
    } });

    for (cls.methods) |method| {
        const kind: FrameKind = if (std.mem.eql(u8, method.name, "init")) .initializer else .method;
        const index = try compileFunction(c, f, method, kind);
        const closure = f.used;
        f.used += 1;
        try emit(c, f, .{ .make_closure = .{ .dst = closure, .function = index } });
        try emit(c, f, .{ .define_method = .{
            .class = class_value,
            .message = try intern(c, method.name),
            .closure = closure,
        } });
        f.used -= 1;
    }

    if (super_reg) |sr| {
        for (f.locals.items, 0..) |l, i| {
            if (l.reg == sr and std.mem.eql(u8, l.name, "super")) {
                if (l.captured) try emit(c, f, .{ .close_upvalues = sr });
                _ = f.locals.orderedRemove(i);
                break;
            }
        }
        f.used -= 1;
    }

    if (class_local == null) {
        try emit(c, f, .{ .define_global = .{ .name = try intern(c, cls.name), .src = class_value } });
        f.used = mark;
    }
}

/// Compiles `expr` into the caller-owned `dst`, which must already be below
/// `used`; temporaries are allocated above the entry watermark and released.
fn compileExprInto(c: *Compiler, f: *Frame, expr: *const ast.Expr, dst: Register) Error!void {
    const mark = f.used;
    defer f.used = mark;
    try compileExpr(c, f, expr, dst);
}

fn binaryMessage(op: ast.BinaryOp) Symbol {
    return builtin(switch (op) {
        .add => .add,
        .subtract => .subtract,
        .multiply => .multiply,
        .divide => .divide,
        .equal => .equal,
        .not_equal => .not_equal,
        .greater => .greater,
        .greater_equal => .greater_equal,
        .less => .less,
        .less_equal => .less_equal,
    });
}

fn compileExpr(c: *Compiler, f: *Frame, expr: *const ast.Expr, dst: Register) Error!void {
    switch (expr.*) {
        .literal => |lit| try loadConstInto(c, f, dst, switch (lit) {
            .number => |n| .{ .number = n },
            .string => |s| .{ .string = s },
            .boolean => |b| .{ .boolean = b },
            .nil => .nil,
        }),
        .grouping => |e| try compileExpr(c, f, e, dst),
        .unary => |u| {
            try compileExprInto(c, f, u.operand, dst);
            const message: Symbol = switch (u.op) {
                .bang => builtin(.not),
                .minus => builtin(.negate),
            };
            try emit(c, f, .{ .send = .{ .dst = dst, .base = dst, .message = message, .argc = 0 } });
        },
        .binary => |b| {
            const base = f.used;
            f.used += 2; // receiver and its one argument slot must stay consecutive
            try compileExprInto(c, f, b.left, base);
            try compileExprInto(c, f, b.right, base + 1);
            try emit(c, f, .{ .send = .{
                .dst = dst,
                .base = base,
                .message = binaryMessage(b.op),
                .argc = 1,
            } });
        },

        .logical => |l| try compileLogical(c, f, l, dst),
        .variable => |name| try moveResolutionInto(c, f, dst, try resolveName(c, f, name)),
        .this => try moveResolutionInto(c, f, dst, try resolveThis(c, f)),
        .assign => |a| {
            try compileExprInto(c, f, a.value, dst);
            switch (try resolveName(c, f, a.name)) {
                .local => |reg| try emit(c, f, .{ .move = .{ .dst = reg, .src = dst } }),
                .upvalue => |index| try emit(c, f, .{ .set_upvalue = .{ .index = index, .src = dst } }),
                .global => |name| try emit(c, f, .{ .set_global = .{ .name = name, .src = dst } }),
            }
        },
        .call => |call| try compileCall(c, f, call, dst),
        .get => |g| {
            const base = f.used;
            f.used += 1;
            try compileExprInto(c, f, g.object, base);
            try emit(c, f, .{ .send = .{
                .dst = dst,
                .base = base,
                .message = try internOverload(c, Symbols.getter_prefix, g.name),
                .argc = 0,
            } });
        },
        .set => |s| {
            const base = f.used;
            f.used += 2; // receiver and its one argument slot
            try compileExprInto(c, f, s.object, base);
            try compileExprInto(c, f, s.value, base + 1);
            f.used = base + 2;
            try emit(c, f, .{ .send = .{
                .dst = dst,
                .base = base,
                .message = try internOverload(c, Symbols.setter_prefix, s.name),
                .argc = 1,
            } });
        },
        .super => |name| {
            const base = f.used;
            const start_class = base + 1;
            f.used += 2;
            try moveResolutionInto(c, f, base, try resolveThis(c, f));
            try moveResolutionInto(c, f, start_class, try resolveSuper(c, f));
            try emit(c, f, .{ .send_super = .{
                .send = .{
                    .dst = dst,
                    .base = base,
                    .message = try internOverload(c, Symbols.getter_prefix, name),
                    .argc = 0,
                },
                .start_class = start_class,
            } });
        },
    }
}

fn compileLogical(c: *Compiler, f: *Frame, l: ast.Logical, dst: Register) Error!void {
    switch (l.op) {
        .@"and" => {
            try compileExprInto(c, f, l.left, dst);
            const end = try emitJump(c, f, .{ .jump_if_false = .{ .cond = dst, .target = 0 } });
            try compileExprInto(c, f, l.right, dst);
            patchJump(f, end);
        },
        .@"or" => {
            try compileExprInto(c, f, l.left, dst);
            const else_jump = try emitJump(c, f, .{ .jump_if_false = .{ .cond = dst, .target = 0 } });
            const end = try emitJump(c, f, .{ .jump = 0 });
            patchJump(f, else_jump);
            try compileExprInto(c, f, l.right, dst);
            patchJump(f, end);
        },
    }
}

fn compileCall(c: *Compiler, f: *Frame, call: ast.Call, dst: Register) Error!void {
    if (call.arguments.len > 255) return error.TooManyArguments;
    const argc: u32 = @intCast(call.arguments.len);
    const base = f.used;
    // super.m(...) needs one extra slot past the arguments for start_class.
    const extra: u32 = if (std.meta.activeTag(call.callee.*) == .super) 2 else 1;
    f.used += argc + extra;

    var message: Symbol = undefined;
    var start_class: ?Register = null;
    switch (call.callee.*) {
        .get => |g| {
            try compileExprInto(c, f, g.object, base);
            message = try intern(c, g.name);
        },
        .super => |name| {
            start_class = base + 1 + argc;
            try moveResolutionInto(c, f, base, try resolveThis(c, f));
            try moveResolutionInto(c, f, start_class.?, try resolveSuper(c, f));
            message = try intern(c, name);
        },
        else => {
            try compileExprInto(c, f, call.callee, base);
            message = try intern(c, "call");
        },
    }
    for (call.arguments, 0..) |arg, i|
        try compileExprInto(c, f, arg, base + 1 + @as(Register, @intCast(i)));

    const send: Send = .{ .dst = dst, .base = base, .message = message, .argc = argc };
    if (start_class) |sc| {
        try emit(c, f, .{ .send_super = .{ .send = send, .start_class = sc } });
    } else {
        try emit(c, f, .{ .send = send });
    }
}

const testing = std.testing;

fn compileTest(arena_alloc: std.mem.Allocator, symbols: *Symbols, source: []const u8) !Artifact {
    var tokenizer: parse.Tokenizer = .init(source);
    const tokens = try tokenizer.tokenize(arena_alloc);
    var parser: parse.Parser = .init(arena_alloc, tokens);
    return compile(arena_alloc, try parser.parse(), symbols);
}

fn expectSend(ops: []const Bytecode, index: usize, message: Symbol, argc: u32) !void {
    switch (ops[index]) {
        .send => |s| {
            try testing.expectEqual(message, s.message);
            try testing.expectEqual(argc, s.argc);
        },
        else => return error.ExpectedSend,
    }
}

test "binary and unary operators lower to builtin sends" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var symbols = try Symbols.init(arena.allocator());
    defer symbols.deinit(arena.allocator());

    const artifact = try compileTest(arena.allocator(), &symbols, "1 + 2 * -3;");
    // 1; load 2; load 3; send negate; send *; send +; close; ret
    try expectSend(artifact.code, 4, builtin(.multiply), 1);
    try expectSend(artifact.code, 5, builtin(.add), 1);
    try testing.expectEqual(@as(usize, 12), symbols.count());
}

test "property sugar sends overload selectors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var symbols = try Symbols.init(arena.allocator());
    defer symbols.deinit(arena.allocator());

    const artifact = try compileTest(arena.allocator(), &symbols, "obj.x; obj.x = 1; obj.m(2);");
    try expectSend(artifact.code, 1, symbols.lookup(".x").?, 0);
    try expectSend(artifact.code, 4, symbols.lookup("=x").?, 1);
    try expectSend(artifact.code, 7, symbols.lookup("m").?, 1);
}

test "locals shadow globals and assignments write back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var symbols = try Symbols.init(arena.allocator());
    defer symbols.deinit(arena.allocator());

    const artifact = try compileTest(arena.allocator(), &symbols, "var x = 1; { var y = 2; y = y + x; }");
    var saw_set_local = false;
    for (artifact.code) |op| switch (op) {
        .move => |m| saw_set_local = saw_set_local or (m.dst == 1 and m.src == 2),
        else => {},
    };
    try testing.expect(saw_set_local);
    // The block's y stayed a register local: its name was never interned.
    try testing.expectEqual(null, symbols.lookup("y"));
}

test "function compiles to a closure and its own frame" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var symbols = try Symbols.init(arena.allocator());
    defer symbols.deinit(arena.allocator());

    const artifact = try compileTest(arena.allocator(), &symbols, "fun add(a, b) { return a + b; } add(1, 2);");
    try testing.expectEqual(@as(usize, 1), artifact.functions.len);
    const fun = artifact.functions[0];
    try testing.expectEqual(@as(u32, 2), fun.arity);
    try testing.expectEqual(@as(usize, 0), fun.upvalues.len);
    // make_closure; define_global; get_global; load 1; load 2; send "call"
    try expectSend(artifact.code, 5, symbols.lookup("call").?, 2);
}

test "nested function captures an upvalue" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var symbols = try Symbols.init(arena.allocator());
    defer symbols.deinit(arena.allocator());

    const artifact = try compileTest(arena.allocator(), &symbols, "fun make() { var x = 1; fun get() { return x; } return get; }");
    // get compiles first: functions[0]; its outer frame is functions[1].
    const inner = artifact.functions[0];
    try testing.expectEqual(@as(usize, 1), inner.upvalues.len);
    try testing.expect(inner.upvalues[0].parent_local);
    try testing.expectEqual(@as(u32, 1), inner.upvalues[0].slot);
    // Returning from `make` must close the captured slot.
    const outer = artifact.functions[1].code;
    var saw_close_before_ret = false;
    for (outer[0 .. outer.len - 1], outer[1..]) |op, next| {
        if (op == .close_upvalues and next == .ret) saw_close_before_ret = true;
    }
    try testing.expect(saw_close_before_ret);
}

test "logical ops short-circuit, print sends to the global" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var symbols = try Symbols.init(arena.allocator());
    defer symbols.deinit(arena.allocator());

    const artifact = try compileTest(arena.allocator(), &symbols, "if (a and b or c) print d;");
    var jumps: usize = 0;
    var saw_print_send = false;
    for (artifact.code) |op| switch (op) {
        .jump_if_false => jumps += 1,
        .send => |s| saw_print_send = saw_print_send or
            (s.message == symbols.lookup("call").? and s.argc == 1),
        else => {},
    };
    try testing.expectEqual(@as(usize, 3), jumps); // and, or, if
    try testing.expect(saw_print_send);
}

test "method frames bind this and init returns the receiver" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var symbols = try Symbols.init(arena.allocator());
    defer symbols.deinit(arena.allocator());

    const artifact = try compileTest(arena.allocator(), &symbols, "class Point { init(x) { this.x = x; } move(dx) { return this.x + dx; } }");
    try testing.expectEqual(@as(usize, 2), artifact.functions.len);
    const init_code = artifact.functions[0].code;
    // init's implicit return yields R0 (the receiver).
    try testing.expectEqual(Bytecode{ .ret = 0 }, init_code[init_code.len - 1]);
    var saw_setter = false;
    for (init_code) |op| switch (op) {
        .send => |s| saw_setter = saw_setter or s.message == symbols.lookup("=x").?,
        else => {},
    };
    try testing.expect(saw_setter);
}

test "super calls and bare super properties lower to send_super" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var symbols = try Symbols.init(arena.allocator());
    defer symbols.deinit(arena.allocator());

    const artifact = try compileTest(arena.allocator(), &symbols, "class A {} class B < A { m() { super.m(); return super.m; } }");
    const method = artifact.functions[artifact.functions.len - 1];
    var saw_call = false;
    var saw_getter = false;
    for (method.code) |op| switch (op) {
        .send_super => |ss| {
            if (ss.send.message == symbols.lookup("m").? and ss.send.argc == 0) saw_call = true;
            if (ss.send.message == symbols.lookup(".m").? and ss.send.argc == 0) saw_getter = true;
        },
        else => {},
    };
    try testing.expect(saw_call);
    try testing.expect(saw_getter);
}

test "errors: this outside a method, no superclass, init value return" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var symbols = try Symbols.init(arena.allocator());
    defer symbols.deinit(arena.allocator());

    try testing.expectError(error.ThisOutsideMethod, compileTest(arena.allocator(), &symbols, "this;"));
    try testing.expectError(error.NoSuperclass, compileTest(arena.allocator(), &symbols, "class A { m() { super.m(); } }"));
    try testing.expectError(error.NoSuperclass, compileTest(arena.allocator(), &symbols, "class A { m() { return super.m; } }"));
    try testing.expectError(error.InitReturnsValue, compileTest(arena.allocator(), &symbols, "class A { init() { return 1; } }"));
}
