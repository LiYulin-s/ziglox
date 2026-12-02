//! Host I/O adapters (`Output`, `Clock`), value formatting, and built-in
//! Smalltalk-style native methods and global functions (`print`, `clock`,
//! `import`, `System`) installed into an `Environment` via compile-time `Symbol`s.

const std = @import("std");
const builtin = @import("builtin");
const Symbols = @import("../Symbols.zig");
const value_mod = @import("../value.zig");
const Environment = @import("Environment.zig");
const Machine = @import("Machine.zig");
const obj = @import("object.zig");

const Gc = value_mod.Gc;
const GcObject = value_mod.GcObject;
const Value = value_mod.Value;
const Class = obj.Class;
const Instance = obj.Instance;
const Closure = obj.Closure;
const BoundMethod = obj.BoundMethod;
const Error = Machine.Error;
const NativeMethodDef = Environment.NativeMethodDef;

/// Output sink used by `Object.print` / `System.show`.
pub const Output = struct {
    ctx: ?*anyopaque = null,
    writeFn: *const fn (ctx: ?*anyopaque, bytes: []const u8) std.mem.Allocator.Error!void = discardWrite,

    pub const discard: Output = .{};

    pub const Buffer = struct {
        gpa: std.mem.Allocator,
        bytes: std.ArrayList(u8) = .empty,

        pub fn init(gpa: std.mem.Allocator) Buffer {
            return .{ .gpa = gpa };
        }

        pub fn deinit(self: *Buffer) void {
            self.bytes.deinit(self.gpa);
        }

        pub fn slice(self: *const Buffer) []const u8 {
            return self.bytes.items;
        }

        pub fn output(self: *Buffer) Output {
            return .{ .ctx = self, .writeFn = writeBuffer };
        }

        fn writeBuffer(ctx: ?*anyopaque, bytes: []const u8) std.mem.Allocator.Error!void {
            const self: *Buffer = @ptrCast(@alignCast(ctx.?));
            try self.bytes.appendSlice(self.gpa, bytes);
        }
    };

    pub fn write(self: Output, bytes: []const u8) std.mem.Allocator.Error!void {
        return self.writeFn(self.ctx, bytes);
    }

    fn discardWrite(_: ?*anyopaque, _: []const u8) std.mem.Allocator.Error!void {}
};

/// Monotonic clock source used by `clock` / `System.clock`.
pub const Clock = struct {
    ctx: ?*anyopaque = null,
    nowFn: *const fn (ctx: ?*anyopaque) f64 = defaultNow,

    pub const default: Clock = .{};

    pub fn now(self: Clock) f64 {
        return self.nowFn(self.ctx);
    }

    fn defaultNow(_: ?*anyopaque) f64 {
        if (builtin.os.tag == .linux) {
            var ts: std.os.linux.timespec = undefined;
            _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
            return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1_000_000_000.0;
        }
        return 0;
    }
};

const object_operators = [_]NativeMethodDef{
    .{ .selector = Symbols.op(.not), .func = nativeObjectNot },
    .{ .selector = Symbols.op(.equal), .func = nativeObjectEqual },
    .{ .selector = Symbols.op(.not_equal), .func = nativeObjectNotEqual },
};

const numeric_methods = [_]NativeMethodDef{
    .{ .selector = Symbols.wellKnown(.to_number), .func = nativeNumericToNumber },
};

const number_operators = [_]NativeMethodDef{
    .{ .selector = Symbols.op(.negate), .func = nativeNumberNegate },
    .{ .selector = Symbols.op(.add), .func = nativeNumberAdd },
    .{ .selector = Symbols.op(.subtract), .func = nativeNumberSubtract },
    .{ .selector = Symbols.op(.multiply), .func = nativeNumberMultiply },
    .{ .selector = Symbols.op(.divide), .func = nativeNumberDivide },
    .{ .selector = Symbols.op(.greater), .func = nativeNumberGreater },
    .{ .selector = Symbols.op(.greater_equal), .func = nativeNumberGreaterEqual },
    .{ .selector = Symbols.op(.less), .func = nativeNumberLess },
    .{ .selector = Symbols.op(.less_equal), .func = nativeNumberLessEqual },
    .{ .selector = Symbols.wellKnown(.mod), .func = nativeNumberMod },
    .{ .selector = Symbols.wellKnown(.floor), .func = nativeNumberFloor },
};

const integer_operators = [_]NativeMethodDef{
    .{ .selector = Symbols.op(.negate), .func = nativeIntegerNegate },
    .{ .selector = Symbols.op(.add), .func = nativeIntegerAdd },
    .{ .selector = Symbols.op(.subtract), .func = nativeIntegerSubtract },
    .{ .selector = Symbols.op(.multiply), .func = nativeIntegerMultiply },
    .{ .selector = Symbols.op(.divide), .func = nativeIntegerDivide },
    .{ .selector = Symbols.op(.greater), .func = nativeIntegerGreater },
    .{ .selector = Symbols.op(.greater_equal), .func = nativeIntegerGreaterEqual },
    .{ .selector = Symbols.op(.less), .func = nativeIntegerLess },
    .{ .selector = Symbols.op(.less_equal), .func = nativeIntegerLessEqual },
    .{ .selector = Symbols.wellKnown(.mod), .func = nativeIntegerMod },
    .{ .selector = Symbols.wellKnown(.floor), .func = nativeIntegerFloor },
};

const string_operators = [_]NativeMethodDef{
    .{ .selector = Symbols.op(.add), .func = nativeStringAdd },
};

const symbol_methods = [_]NativeMethodDef{
    .{ .selector = Symbols.wellKnown(.to_string), .func = nativeSymbolToString },
};

const system_methods = [_]NativeMethodDef{
    .{ .selector = Symbols.wellKnown(.show), .func = nativePrint },
    .{ .selector = Symbols.wellKnown(.clock), .func = nativeClock },
};

/// Installs core language operator and value methods on `Object`, `Numeric`,
/// `Number`, `Integer`, `String`, and `Symbol`.
pub fn installCoreOperators(env: *Environment) Gc.Error!void {
    try env.registerMethods(env.builtinClass(.object), &object_operators);
    try env.registerMethods(env.builtinClass(.numeric), &numeric_methods);
    try env.registerMethods(env.builtinClass(.number), &number_operators);
    try env.registerMethods(env.builtinClass(.integer), &integer_operators);
    try env.registerMethods(env.builtinClass(.string), &string_operators);
    try env.registerMethods(env.builtinClass(.symbol), &symbol_methods);
}

/// Installs standard library features into `env`: `Object.print`, `Object.instance_eval`,
/// `Class.class_eval`, global `clock`, `import`, `eval`, and the `System` module (`show`, `clock`).
pub fn installStdlib(env: *Environment) Gc.Error!void {
    try env.registerObjectMethod(Symbols.wellKnown(.print), nativePrint);
    try env.registerObjectMethod(Symbols.wellKnown(.instance_eval), nativeInstanceEval);
    try env.registerMethod(env.builtinClass(.class), Symbols.wellKnown(.class_eval), nativeClassEval);
    try env.defineGlobalNative(Symbols.wellKnown(.clock), nativeClock);
    try env.defineGlobalNative(Symbols.wellKnown(.import), nativeImport);
    try env.defineGlobalNative(Symbols.wellKnown(.eval), nativeEval);
    _ = try env.defineNativeModule(Symbols.wellKnown(.system), &system_methods);
}

pub fn formatValue(env: *Environment, value: Value) std.mem.Allocator.Error!void {
    switch (value) {
        .nil => try env.output.write("nil"),
        .boolean => |b| try env.output.write(if (b) "true" else "false"),
        .integer => |n| {
            var buf: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
            try env.output.write(text);
        },
        .number => |n| {
            var buf: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
            try env.output.write(text);
        },
        .symbol => |id| {
            try env.output.write(":");
            try env.output.write(env.symbolSpelling(id));
        },
        .heap => |o| switch (o.head.kind) {
            .string => try env.output.write(o.stringBytes()),
            .object => switch (obj.tagOf(o)) {
                .class => try env.output.write(env.symbolSpelling(o.as(Class).name)),
                .instance => {
                    const cls = o.as(Instance).class.as(Class);
                    try env.output.write(env.symbolSpelling(cls.name));
                    try env.output.write(" instance");
                },
                .closure => {
                    try env.output.write("<fn ");
                    try env.output.write(env.symbolSpelling(o.as(Closure).name));
                    try env.output.write(">");
                },
                .bound_method => try formatValue(env, .{ .heap = o.as(BoundMethod).method }),
                .native_method => try env.output.write("<native fn>"),
                .upvalue, .table => unreachable,
            },
            .root => unreachable,
        },
    }
}

fn nativeObjectNot(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    if (args.len != 0) return error.ArityMismatch;
    return .{ .boolean = !receiver.isTruthy() };
}

fn nativeObjectEqual(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    if (args.len != 1) return error.ArityMismatch;
    return .{ .boolean = receiver.eql(args[0]) };
}

fn nativeObjectNotEqual(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    if (args.len != 1) return error.ArityMismatch;
    return .{ .boolean = !receiver.eql(args[0]) };
}

fn nativeNumericToNumber(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    if (args.len != 0) return error.ArityMismatch;
    return switch (receiver) {
        .number => receiver,
        .integer => |n| .{ .number = @floatFromInt(n) },
        else => error.InvalidOperand,
    };
}

fn nativeNumberNegate(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    if (args.len != 0) return error.ArityMismatch;
    return .{ .number = -receiver.number };
}

fn expectNumberArg(args: []const Value) Error!f64 {
    if (args.len != 1) return error.ArityMismatch;
    return switch (args[0]) {
        .number => |n| n,
        else => error.InvalidOperand,
    };
}

fn modFloorFloat(a: f64, b: f64) f64 {
    return a - @floor(a / b) * b;
}

fn nativeNumberAdd(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .number = receiver.number + try expectNumberArg(args) };
}

fn nativeNumberSubtract(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .number = receiver.number - try expectNumberArg(args) };
}

fn nativeNumberMultiply(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .number = receiver.number * try expectNumberArg(args) };
}

fn nativeNumberDivide(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .number = receiver.number / try expectNumberArg(args) };
}

fn nativeNumberGreater(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .boolean = receiver.number > try expectNumberArg(args) };
}

fn nativeNumberGreaterEqual(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .boolean = receiver.number >= try expectNumberArg(args) };
}

fn nativeNumberLess(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .boolean = receiver.number < try expectNumberArg(args) };
}

fn nativeNumberLessEqual(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .boolean = receiver.number <= try expectNumberArg(args) };
}

fn nativeNumberMod(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .number = modFloorFloat(receiver.number, try expectNumberArg(args)) };
}

fn nativeNumberFloor(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    switch (args.len) {
        0 => {
            const fl = @floor(receiver.number);
            if (std.math.isNan(fl) or fl < -9223372036854775808.0 or fl >= 9223372036854775808.0) {
                return error.InvalidOperand;
            }
            return .{ .integer = @intFromFloat(fl) };
        },
        1 => return .{ .number = @floor(receiver.number / try expectNumberArg(args)) },
        else => return error.ArityMismatch,
    }
}

fn expectIntegerArg(args: []const Value) Error!i64 {
    if (args.len != 1) return error.ArityMismatch;
    return switch (args[0]) {
        .integer => |i| i,
        else => error.InvalidOperand,
    };
}

fn divTruncInt(a: i64, b: i64) Error!i64 {
    if (b == 0) return error.DivisionByZero;
    if (a == std.math.minInt(i64) and b == -1) return std.math.minInt(i64);
    return @divTrunc(a, b);
}

fn divFloorInt(a: i64, b: i64) Error!i64 {
    if (b == 0) return error.DivisionByZero;
    if (a == std.math.minInt(i64) and b == -1) return std.math.minInt(i64);
    return @divFloor(a, b);
}

fn modFloorInt(a: i64, b: i64) Error!i64 {
    if (b == 0) return error.DivisionByZero;
    if (a == std.math.minInt(i64) and b == -1) return 0;
    const r = @rem(a, b);
    return if (r != 0 and (r < 0) != (b < 0)) r + b else r;
}

fn nativeIntegerNegate(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    if (args.len != 0) return error.ArityMismatch;
    return .{ .integer = -%receiver.integer };
}

fn nativeIntegerAdd(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .integer = receiver.integer +% try expectIntegerArg(args) };
}

fn nativeIntegerSubtract(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .integer = receiver.integer -% try expectIntegerArg(args) };
}

fn nativeIntegerMultiply(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .integer = receiver.integer *% try expectIntegerArg(args) };
}

fn nativeIntegerDivide(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .integer = try divTruncInt(receiver.integer, try expectIntegerArg(args)) };
}

fn nativeIntegerGreater(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .boolean = receiver.integer > try expectIntegerArg(args) };
}

fn nativeIntegerGreaterEqual(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .boolean = receiver.integer >= try expectIntegerArg(args) };
}

fn nativeIntegerLess(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .boolean = receiver.integer < try expectIntegerArg(args) };
}

fn nativeIntegerLessEqual(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .boolean = receiver.integer <= try expectIntegerArg(args) };
}

fn nativeIntegerMod(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return .{ .integer = try modFloorInt(receiver.integer, try expectIntegerArg(args)) };
}

fn nativeIntegerFloor(_: *Machine, receiver: Value, args: []const Value) Error!Value {
    return switch (args.len) {
        0 => receiver,
        1 => .{ .integer = try divFloorInt(receiver.integer, try expectIntegerArg(args)) },
        else => error.ArityMismatch,
    };
}

fn nativeStringAdd(vm: *Machine, receiver: Value, args: []const Value) Error!Value {
    if (args.len != 1) return error.ArityMismatch;
    if (args[0] != .heap or args[0].heap.head.kind != .string) return error.InvalidOperand;

    const a = receiver.heap.stringBytes();
    const b = args[0].heap.stringBytes();
    const total = a.len + b.len;

    var stack_buf: [256]u8 = undefined;
    const combined = if (total <= stack_buf.len) blk: {
        @memcpy(stack_buf[0..a.len], a);
        @memcpy(stack_buf[a.len..total], b);
        break :blk stack_buf[0..total];
    } else blk: {
        const heap_buf = try vm.gpa.alloc(u8, total);
        @memcpy(heap_buf[0..a.len], a);
        @memcpy(heap_buf[a.len..total], b);
        break :blk heap_buf;
    };
    defer if (total > stack_buf.len) vm.gpa.free(combined);

    const interned = try vm.env.gc.internString(combined);
    return .{ .heap = interned };
}

fn nativeSymbolToString(vm: *Machine, receiver: Value, args: []const Value) Error!Value {
    if (args.len != 0) return error.ArityMismatch;
    const interned = try vm.env.gc.internString(vm.env.symbolSpelling(receiver.symbol));
    return .{ .heap = interned };
}

fn nativePrint(vm: *Machine, receiver: Value, args: []const Value) Error!Value {
    const value = switch (args.len) {
        0 => receiver,
        1 => args[0],
        else => return error.ArityMismatch,
    };
    try formatValue(vm.env, value);
    try vm.env.output.write("\n");
    return .nil;
}

fn nativeClock(vm: *Machine, _: Value, args: []const Value) Error!Value {
    if (args.len != 0) return error.ArityMismatch;
    return .{ .number = vm.env.clock.now() };
}

fn nativeImport(vm: *Machine, _: Value, args: []const Value) Error!Value {
    if (args.len != 1) return error.ArityMismatch;
    if (args[0] != .heap or args[0].heap.head.kind != .string) return error.InvalidOperand;
    // Extract string `*GcObject` before re-entering `vm`, as `vm.regs` may reallocate.
    const spec_str = args[0].heap;
    return vm.importModule(spec_str.stringBytes());
}

fn nativeEval(vm: *Machine, _: Value, args: []const Value) Error!Value {
    if (args.len < 1 or args.len > 2) return error.ArityMismatch;
    if (args[0] != .heap or args[0].heap.head.kind != .string) return error.InvalidOperand;
    const target_global: ?*GcObject = if (args.len == 2) blk: {
        if (args[1] != .heap or args[1].heap.head.kind != .object or obj.tagOf(args[1].heap) != .instance) {
            return error.InvalidOperand;
        }
        break :blk args[1].heap;
    } else null;
    // Extract heap handles before re-entering `vm`, as `vm.regs` may reallocate.
    const code_str = args[0].heap;
    const recv_global = target_global orelse vm.currentGlobalObject();
    return vm.evalDynamic(code_str.stringBytes(), .{ .heap = recv_global }, target_global, .eval, null);
}

fn nativeInstanceEval(vm: *Machine, receiver: Value, args: []const Value) Error!Value {
    if (args.len != 1) return error.ArityMismatch;
    if (args[0] != .heap or args[0].heap.head.kind != .string) return error.InvalidOperand;
    const code_str = args[0].heap;
    return vm.evalDynamic(code_str.stringBytes(), receiver, null, .instance_eval, null);
}

fn nativeClassEval(vm: *Machine, receiver: Value, args: []const Value) Error!Value {
    if (args.len != 1) return error.ArityMismatch;
    if (args[0] != .heap or args[0].heap.head.kind != .string) return error.InvalidOperand;
    if (receiver != .heap or receiver.heap.head.kind != .object or obj.tagOf(receiver.heap) != .class) {
        return error.InvalidOperand;
    }
    const code_str = args[0].heap;
    const superclass = receiver.heap.as(Class).superclass;
    return vm.evalDynamic(code_str.stringBytes(), receiver, null, .class_eval, superclass);
}
