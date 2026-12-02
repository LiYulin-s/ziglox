//! AST to register-bytecode compiler for the message-send Lox.
//!
//! Calling conventions:
//! - Every expression is a send. `expr.name` / `expr.name = v` send the
//!   getter/setter overload selectors `.name` / `=name`; `expr.name(args)`
//!   sends the plain method symbol `name`; global calls `name(args)` load the
//!   global object and send `name`; other `f(args)` send `"call"`.
//! - `super.m(args)` compiles to `send_super` with plain selector `m`;
//!   bare `super.m` compiles to `send_super` with getter selector `.m`.
//!
//! Identifiers and `:symbol` literals enter the compiler already interned as
//! `Symbol` IDs; zero identifier strings exist inside the compiler or artifact.

const std = @import("std");
const parse = @import("../parse.zig");
const Symbols = @import("../Symbols.zig");
const Scope = @import("Scope.zig");
const bytecode = @import("bytecode.zig");

const ast = parse.ast;
const Symbol = bytecode.Symbol;
const Register = bytecode.Register;
const Bytecode = bytecode.Bytecode;
const Send = bytecode.Send;

const Compiler = @This();

gpa: std.mem.Allocator,
symbols: *Symbols,
symbols_gpa: std.mem.Allocator,
/// Shared constant pool; `load_const` indexes it.
constants: std.ArrayList(Constant) = .empty,
/// Shared function table; `make_closure` indexes it.
functions: std.ArrayList(Function) = .empty,

pub const Constant = union(enum) {
    number: f64,
    integer: i64,
    /// Borrowed parser bytes; must outlive the artifact.
    string: []const u8,
    symbol: Symbol,
    nil,
    boolean: bool,
};

pub const UpvalueDesc = Scope.UpvalueDesc;

pub const Function = struct {
    name: Symbol,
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

pub const Mode = enum {
    script,
    eval,
    instance_eval,
    class_eval,
};

pub const CompileOptions = struct {
    mode: Mode = .script,
    /// When `mode == .class_eval`, binds `super` at R1 if the target class has a superclass.
    has_superclass: bool = false,
};

pub const Error = error{
    ReturnAtTopLevel,
    InheritSelf,
    TooManyArguments,
    TooManyParameters,
    InitReturnsValue,
} || Scope.Error;

/// Compiles `stmts` as the script frame; builtins in `symbols` must be loaded.
pub fn compile(gpa: std.mem.Allocator, stmts: []const ast.Stmt, symbols: *Symbols) Error!Artifact {
    return compileWithOptions(gpa, gpa, stmts, symbols, .{});
}

pub fn compileWithSymbolAllocator(
    gpa: std.mem.Allocator,
    symbols_gpa: std.mem.Allocator,
    stmts: []const ast.Stmt,
    symbols: *Symbols,
) Error!Artifact {
    return compileWithOptions(gpa, symbols_gpa, stmts, symbols, .{});
}

pub fn compileWithOptions(
    gpa: std.mem.Allocator,
    symbols_gpa: std.mem.Allocator,
    stmts: []const ast.Stmt,
    symbols: *Symbols,
    options: CompileOptions,
) Error!Artifact {
    var compiler: Compiler = .{
        .gpa = gpa,
        .symbols = symbols,
        .symbols_gpa = symbols_gpa,
    };
    errdefer {
        for (compiler.functions.items) |f| {
            gpa.free(f.upvalues);
            gpa.free(f.code);
        }
        compiler.functions.deinit(gpa);
        compiler.constants.deinit(gpa);
    }

    const root_kind: Scope.Kind = switch (options.mode) {
        .script => .script,
        .eval => .eval,
        .instance_eval => .instance_eval,
        .class_eval => .class_eval,
    };
    var scope: Scope = .{ .kind = root_kind };
    defer scope.deinit(gpa);

    switch (options.mode) {
        .script, .eval => {},
        .instance_eval => {
            try scope.declareSynthetic(gpa, Symbols.wellKnown(.this), 0);
        },
        .class_eval => {
            try scope.declareSynthetic(gpa, Symbols.wellKnown(.this), 0);
            if (options.has_superclass) {
                try scope.declareSynthetic(gpa, Symbols.wellKnown(.super), 1);
                scope.used = 2;
            }
        },
    }

    const code = if (options.mode == .script)
        try compileBody(&compiler, &scope, stmts)
    else
        try compileEvalBody(&compiler, &scope, stmts);
    errdefer gpa.free(code);

    return .{
        .code = code,
        .constants = try compiler.constants.toOwnedSlice(gpa),
        .functions = try compiler.functions.toOwnedSlice(gpa),
    };
}

fn internOverload(c: *Compiler, prefix: Symbols.Prefix, base: Symbol) Error!Symbol {
    return c.symbols.internPrefixed(c.symbols_gpa, prefix, base);
}

fn constEql(a: Constant, b: Constant) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .number => |n| @as(u64, @bitCast(n)) == @as(u64, @bitCast(b.number)),
        .integer => |n| n == b.integer,
        .string => |s| std.mem.eql(u8, s, b.string),
        .symbol => |s| s == b.symbol,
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

fn loadConstInto(c: *Compiler, f: *Scope, dst: Register, value: Constant) Error!void {
    try f.emit(c.gpa, .{ .load_const = .{ .dst = dst, .index = try addConst(c, value) } });
}

fn moveResolutionInto(c: *Compiler, f: *Scope, dst: Register, res: Scope.Resolution) Error!void {
    switch (res) {
        .local => |reg| try f.emit(c.gpa, .{ .move = .{ .dst = dst, .src = reg } }),
        .upvalue => |index| try f.emit(c.gpa, .{ .get_upvalue = .{ .dst = dst, .index = index } }),
        .global => |name| try f.emit(c.gpa, .{ .get_global = .{ .dst = dst, .name = name } }),
    }
}

/// Emits the frame's trailing return: `this` for initializers, else nil.
/// `close_upvalues 0` precedes it unconditionally; with no open upvalues it
/// is a no-op, and depth-0 captured locals have no scope end to close them.
fn emitReturn(c: *Compiler, f: *Scope, reg: ?Register) Error!void {
    try f.emit(c.gpa, .{ .close_upvalues = 0 });
    if (reg) |r| return f.emit(c.gpa, .{ .ret = r });
    switch (f.kind) {
        .initializer => try f.emit(c.gpa, .{ .ret = 0 }),
        else => {
            try loadConstInto(c, f, f.used, .nil);
            try f.emit(c.gpa, .{ .ret = f.used });
        },
    }
}

/// Compiles a statement list as frame `f`, returning the owned instruction
/// slice including the trailing return.
fn compileBody(c: *Compiler, f: *Scope, stmts: []const ast.Stmt) Error![]Bytecode {
    for (stmts) |stmt| try compileStmt(c, f, stmt);
    try emitReturn(c, f, null);
    return f.code.toOwnedSlice(c.gpa);
}

/// Compiles an `eval` / `instance_eval` / `class_eval` body, returning the value
/// of the final `.expression` statement (or `nil` when empty / non-expression).
fn compileEvalBody(c: *Compiler, f: *Scope, stmts: []const ast.Stmt) Error![]Bytecode {
    if (stmts.len == 0) {
        try emitReturn(c, f, null);
        return f.code.toOwnedSlice(c.gpa);
    }
    for (stmts[0 .. stmts.len - 1]) |stmt| try compileStmt(c, f, stmt);
    switch (stmts[stmts.len - 1]) {
        .expression => |e| {
            const dst = f.used;
            f.used += 1;
            try compileExprInto(c, f, e, dst);
            try emitReturn(c, f, dst);
        },
        else => |last| {
            try compileStmt(c, f, last);
            try emitReturn(c, f, null);
        },
    }
    return f.code.toOwnedSlice(c.gpa);
}

/// Compiles a named function/method as a child frame and appends it to the
/// shared function table, returning its index. `kind` `.method`/`.initializer`
/// binds `this` at R0; parameters take R1 onward.
fn compileFunction(c: *Compiler, parent: *Scope, fun: ast.Function, kind: Scope.Kind) Error!u32 {
    if (fun.parameters.len > 255) return error.TooManyParameters;
    var f: Scope = .{ .kind = kind, .parent = parent };
    defer f.deinit(c.gpa);

    const r0_sym: ?Symbol = if (kind == .method or kind == .initializer)
        Symbols.wellKnown(.this)
    else
        null;
    try f.declareSynthetic(c.gpa, r0_sym, 0);
    for (fun.parameters, 1..) |param, i| {
        if (f.resolveLocal(param) != null) return error.RedeclaredName;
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
fn compileFunDecl(c: *Compiler, f: *Scope, fun: ast.Function) Error!void {
    if (f.kind == .class_eval and f.parent == null and f.scope_depth == 0) {
        const method_kind: Scope.Kind = if (fun.name == Symbols.wellKnown(.init)) .initializer else .method;
        const dst = f.used;
        f.used += 1;
        defer f.used -= 1;
        const index = try compileFunction(c, f, fun, method_kind);
        try f.emit(c.gpa, .{ .make_closure = .{ .dst = dst, .function = index } });
        try f.emit(c.gpa, .{ .define_method = .{
            .class = 0, // R0 holds the target Class in `class_eval`.
            .message = fun.name,
            .closure = dst,
        } });
        return;
    }
    if (f.isGlobal()) {
        const dst = f.used;
        f.used += 1;
        defer f.used -= 1;
        const index = try compileFunction(c, f, fun, .function);
        try f.emit(c.gpa, .{ .make_closure = .{ .dst = dst, .function = index } });
        try f.emit(c.gpa, .{ .define_global = .{ .name = fun.name, .src = dst } });
        return;
    }
    // Bind the name before compiling the body: the closure captures its own
    // slot so `fun f() { f(); }` recurses through an upvalue.
    const reg = (try f.declare(c.gpa, fun.name, true)).?;
    const index = try compileFunction(c, f, fun, .function);
    try f.emit(c.gpa, .{ .make_closure = .{ .dst = reg, .function = index } });
}

fn compileBlock(c: *Compiler, f: *Scope, stmts: []const ast.Stmt) Error!void {
    const mark = f.used;
    f.scope_depth += 1;
    for (stmts) |stmt| try compileStmt(c, f, stmt);
    f.scope_depth -= 1;
    try f.popLocals(c.gpa, mark);
}

fn compileStmt(c: *Compiler, f: *Scope, stmt: ast.Stmt) Error!void {
    switch (stmt) {
        .expression => |e| {
            const dst = f.used;
            f.used += 1;
            try compileExprInto(c, f, e, dst);
            f.used -= 1;
        },
        .var_decl => |v| {
            if (try f.declare(c.gpa, v.name, false)) |reg| {
                if (v.initializer) |e| {
                    try compileExprInto(c, f, e, reg);
                } else {
                    try loadConstInto(c, f, reg, .nil);
                }
                f.markInitialized();
            } else {
                const dst = f.used;
                f.used += 1;
                if (v.initializer) |e| {
                    try compileExprInto(c, f, e, dst);
                } else {
                    try loadConstInto(c, f, dst, .nil);
                }
                try f.emit(c.gpa, .{ .define_global = .{ .name = v.name, .src = dst } });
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
            const else_jump = try f.emitJump(c.gpa, .{ .jump_if_false = .{ .cond = cond, .target = 0 } });
            try compileStmt(c, f, if_stmt.then_branch.*);
            if (if_stmt.else_branch) |eb| {
                const end_jump = try f.emitJump(c.gpa, .{ .jump = 0 });
                f.patchJump(else_jump);
                try compileStmt(c, f, eb.*);
                f.patchJump(end_jump);
            } else {
                f.patchJump(else_jump);
            }
        },
        .while_stmt => |w| {
            const top = f.here();
            const cond = f.used;
            f.used += 1;
            try compileExprInto(c, f, w.condition, cond);
            f.used -= 1;
            const exit_jump = try f.emitJump(c.gpa, .{ .jump_if_false = .{ .cond = cond, .target = 0 } });
            try compileStmt(c, f, w.body.*);
            try f.emit(c.gpa, .{ .jump = top });
            f.patchJump(exit_jump);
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

fn compileClass(c: *Compiler, f: *Scope, cls: ast.Class) Error!void {
    if (cls.superclass) |se| {
        if (se.* == .variable and se.variable == cls.name) {
            return error.InheritSelf;
        }
    }

    const mark = f.used;
    // Local classes reserve their local register first so `super` sits strictly
    // above it and popping `super` never reclaims the class's local register.
    const class_local = try f.declare(c.gpa, cls.name, true);
    const class_value = class_local orelse blk: {
        const reg = f.used;
        f.used += 1;
        break :blk reg;
    };

    const sym_super = Symbols.wellKnown(.super);
    var super_reg: ?Register = null;
    if (cls.superclass) |se| {
        super_reg = f.used;
        f.used += 1;
        try compileExprInto(c, f, se, super_reg.?);
        try f.declareSynthetic(c.gpa, sym_super, super_reg.?);
    }

    try f.emit(c.gpa, .{ .make_class = .{
        .dst = class_value,
        .name = cls.name,
        .superclass = super_reg,
    } });

    const sym_init = Symbols.wellKnown(.init);
    for (cls.methods) |method| {
        const kind: Scope.Kind = if (method.name == sym_init) .initializer else .method;
        const index = try compileFunction(c, f, method, kind);
        const closure = f.used;
        f.used += 1;
        try f.emit(c.gpa, .{ .make_closure = .{ .dst = closure, .function = index } });
        try f.emit(c.gpa, .{ .define_method = .{
            .class = class_value,
            .message = method.name,
            .closure = closure,
        } });
        f.used -= 1;
    }

    if (super_reg) |sr| {
        for (f.locals.items, 0..) |l, i| {
            if (l.reg == sr and l.name == sym_super) {
                if (l.captured) try f.emit(c.gpa, .{ .close_upvalues = sr });
                _ = f.locals.orderedRemove(i);
                break;
            }
        }
        f.used -= 1;
    }

    if (class_local == null) {
        try f.emit(c.gpa, .{ .define_global = .{ .name = cls.name, .src = class_value } });
        f.used = mark;
    }
}

/// Compiles `expr` into the caller-owned `dst`, which must already be below
/// `used`; temporaries are allocated above the entry watermark and released.
fn compileExprInto(c: *Compiler, f: *Scope, expr: *const ast.Expr, dst: Register) Error!void {
    const mark = f.used;
    defer f.used = mark;
    try compileExpr(c, f, expr, dst);
}

fn binaryMessage(op: ast.BinaryOp) Symbol {
    return Symbols.op(switch (op) {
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

fn compileExpr(c: *Compiler, f: *Scope, expr: *const ast.Expr, dst: Register) Error!void {
    switch (expr.*) {
        .literal => |lit| try loadConstInto(c, f, dst, switch (lit) {
            .number => |n| .{ .number = n },
            .integer => |n| .{ .integer = n },
            .string => |s| .{ .string = s },
            .symbol => |s| .{ .symbol = s },
            .boolean => |b| .{ .boolean = b },
            .nil => .nil,
        }),
        .grouping => |e| try compileExpr(c, f, e, dst),
        .unary => |u| {
            try compileExprInto(c, f, u.operand, dst);
            const message: Symbol = switch (u.op) {
                .bang => Symbols.op(.not),
                .minus => Symbols.op(.negate),
            };
            try f.emit(c.gpa, .{ .send = .{ .dst = dst, .base = dst, .message = message, .argc = 0 } });
        },
        .binary => |b| {
            const base = f.used;
            f.used += 2; // receiver and its one argument slot must stay consecutive
            try compileExprInto(c, f, b.left, base);
            try compileExprInto(c, f, b.right, base + 1);
            try f.emit(c.gpa, .{ .send = .{
                .dst = dst,
                .base = base,
                .message = binaryMessage(b.op),
                .argc = 1,
            } });
        },
        .logical => |l| try compileLogical(c, f, l, dst),
        .variable => |name| try moveResolutionInto(c, f, dst, try f.resolveName(c.gpa, name)),
        .this => try moveResolutionInto(c, f, dst, try f.resolveThis(c.gpa)),
        .assign => |a| {
            try compileExprInto(c, f, a.value, dst);
            switch (try f.resolveName(c.gpa, a.name)) {
                .local => |reg| try f.emit(c.gpa, .{ .move = .{ .dst = reg, .src = dst } }),
                .upvalue => |index| try f.emit(c.gpa, .{ .set_upvalue = .{ .index = index, .src = dst } }),
                .global => |name| try f.emit(c.gpa, .{ .set_global = .{ .name = name, .src = dst } }),
            }
        },
        .call => |call| try compileCall(c, f, call, dst),
        .get => |g| {
            const base = f.used;
            f.used += 1;
            try compileExprInto(c, f, g.object, base);
            try f.emit(c.gpa, .{ .send = .{
                .dst = dst,
                .base = base,
                .message = try internOverload(c, .getter, g.name),
                .argc = 0,
            } });
        },
        .set => |s| {
            const base = f.used;
            f.used += 2; // receiver and its one argument slot
            try compileExprInto(c, f, s.object, base);
            try compileExprInto(c, f, s.value, base + 1);
            f.used = base + 2;
            try f.emit(c.gpa, .{ .send = .{
                .dst = dst,
                .base = base,
                .message = try internOverload(c, .setter, s.name),
                .argc = 1,
            } });
        },
        .super => |name| {
            const base = f.used;
            const start_class = base + 1;
            f.used += 2;
            try moveResolutionInto(c, f, base, try f.resolveThis(c.gpa));
            try moveResolutionInto(c, f, start_class, try f.resolveSuper(c.gpa));
            try f.emit(c.gpa, .{ .send_super = .{
                .send = .{
                    .dst = dst,
                    .base = base,
                    .message = try internOverload(c, .getter, name),
                    .argc = 0,
                },
                .start_class = start_class,
            } });
        },
    }
}

fn compileLogical(c: *Compiler, f: *Scope, l: ast.Logical, dst: Register) Error!void {
    switch (l.op) {
        .@"and" => {
            try compileExprInto(c, f, l.left, dst);
            const end = try f.emitJump(c.gpa, .{ .jump_if_false = .{ .cond = dst, .target = 0 } });
            try compileExprInto(c, f, l.right, dst);
            f.patchJump(end);
        },
        .@"or" => {
            try compileExprInto(c, f, l.left, dst);
            const else_jump = try f.emitJump(c.gpa, .{ .jump_if_false = .{ .cond = dst, .target = 0 } });
            const end = try f.emitJump(c.gpa, .{ .jump = 0 });
            f.patchJump(else_jump);
            try compileExprInto(c, f, l.right, dst);
            f.patchJump(end);
        },
    }
}

fn compileCall(c: *Compiler, f: *Scope, call: ast.Call, dst: Register) Error!void {
    if (call.arguments.len > 255) return error.TooManyArguments;
    const argc: u32 = @intCast(call.arguments.len);
    const base = f.used;
    // super.m(...) needs one extra slot past the arguments for start_class.
    const extra: u32 = if (std.meta.activeTag(call.callee.*) == .super) 2 else 1;
    f.used += argc + extra;

    const sym_call = Symbols.wellKnown(.call);
    var message: Symbol = undefined;
    var start_class: ?Register = null;
    switch (call.callee.*) {
        .get => |g| {
            try compileExprInto(c, f, g.object, base);
            message = g.name;
        },
        .super => |name| {
            start_class = base + 1 + argc;
            try moveResolutionInto(c, f, base, try f.resolveThis(c.gpa));
            try moveResolutionInto(c, f, start_class.?, try f.resolveSuper(c.gpa));
            message = name;
        },
        .variable => |name| switch (try f.resolveName(c.gpa, name)) {
            .global => |sym| {
                try f.emit(c.gpa, .{ .load_global_object = base });
                message = sym;
            },
            .local => |reg| {
                try f.emit(c.gpa, .{ .move = .{ .dst = base, .src = reg } });
                message = sym_call;
            },
            .upvalue => |index| {
                try f.emit(c.gpa, .{ .get_upvalue = .{ .dst = base, .index = index } });
                message = sym_call;
            },
        },
        else => {
            try compileExprInto(c, f, call.callee, base);
            message = sym_call;
        },
    }
    for (call.arguments, 0..) |arg, i|
        try compileExprInto(c, f, arg, base + 1 + @as(Register, @intCast(i)));

    const send: Send = .{ .dst = dst, .base = base, .message = message, .argc = argc };
    if (start_class) |sc| {
        try f.emit(c.gpa, .{ .send_super = .{ .send = send, .start_class = sc } });
    } else {
        try f.emit(c.gpa, .{ .send = send });
    }
}
