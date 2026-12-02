//! Zig-level VM tests covering behaviors outside the official `.lox` suite:
//! GC leak invariants under allocation stress and error unwinds, exact
//! `Machine.Error` variants, C-ABI `JitBlock` injection, `Environment` native
//! registration, core classes in global scope, `method_missing`, and isolated
//! `import(string)` module loading, caching, relative resolution, and cycles.

const std = @import("std");
const parse = @import("../parse.zig");
const bytecode = @import("../bytecode.zig");
const Symbols = @import("../Symbols.zig");
const Gc = @import("../value/Gc.zig");
const gc_mod = @import("../gc.zig");
const vm_mod = @import("../vm.zig");

const Environment = vm_mod.Environment;
const Machine = vm_mod.Machine;
const Trace = vm_mod.Trace;
const Loader = vm_mod.Loader;
const Output = vm_mod.Output;
const object = vm_mod.object;
const Value = vm_mod.Value;
const testing = std.testing;

fn expectLoxOutput(source: []const u8, expected: []const u8) !void {
    {
        var rc = gc_mod.Refcount.init(testing.allocator);
        defer rc.deinit();
        const out = try vm_mod.evalToOutput(testing.allocator, rc.gc(), source, .{});
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(expected, out);
        try testing.expectEqual(@as(usize, 0), rc.live_objects);
    }
    {
        var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512, .growth_factor = 2 });
        defer tr.deinit();
        const out = try vm_mod.evalToOutput(testing.allocator, tr.gc(), source, .{});
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(expected, out);
        try tr.gc().collect();
        try testing.expectEqual(@as(usize, 0), tr.live_objects);
    }
}

fn expectLoxError(source: []const u8, expected_err: anyerror) !void {
    {
        var rc = gc_mod.Refcount.init(testing.allocator);
        defer rc.deinit();
        try testing.expectError(expected_err, vm_mod.evalToOutput(testing.allocator, rc.gc(), source, .{}));
        try testing.expectEqual(@as(usize, 0), rc.live_objects);
    }
    {
        var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512 });
        defer tr.deinit();
        try testing.expectError(expected_err, vm_mod.evalToOutput(testing.allocator, tr.gc(), source, .{}));
        try tr.gc().collect();
        try testing.expectEqual(@as(usize, 0), tr.live_objects);
    }
}

fn evalWithEnvSetup(
    gpa: std.mem.Allocator,
    gc: Gc,
    source: []const u8,
    bare_env: bool,
    setupFn: *const fn (env: *Environment) Gc.Error!void,
) ![]u8 {
    var buf = Output.Buffer.init(gpa);
    errdefer buf.deinit();

    var env = if (bare_env)
        try Environment.initBare(gpa, gc, .{ .output = buf.output() })
    else
        try Environment.init(gpa, gc, .{ .output = buf.output() });
    defer env.deinit();

    try setupFn(&env);

    var vm = Machine.init(gpa, &env, .{});
    defer vm.deinit();

    try vm.eval(source, null);
    return buf.bytes.toOwnedSlice(gpa);
}

fn expectSetupOutput(
    source: []const u8,
    expected: []const u8,
    bare_env: bool,
    setupFn: *const fn (env: *Environment) Gc.Error!void,
) !void {
    {
        var rc = gc_mod.Refcount.init(testing.allocator);
        defer rc.deinit();
        const out = try evalWithEnvSetup(testing.allocator, rc.gc(), source, bare_env, setupFn);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(expected, out);
        try testing.expectEqual(@as(usize, 0), rc.live_objects);
    }
    {
        var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512, .growth_factor = 2 });
        defer tr.deinit();
        const out = try evalWithEnvSetup(testing.allocator, tr.gc(), source, bare_env, setupFn);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(expected, out);
        try tr.gc().collect();
        try testing.expectEqual(@as(usize, 0), tr.live_objects);
    }
}

test "vm: allocation stress triggers safepoint Tracing GC and stays leak-free" {
    const source =
        \\class Box {
        \\    init(v) { this.v = v; }
        \\}
        \\var acc = "";
        \\var i = 0;
        \\while (i < 200) {
        \\    var b = Box("item-" + "x");
        \\    if (i == 199) acc = b.v;
        \\    i = i + 1;
        \\}
        \\print acc;
    ;

    var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512, .growth_factor = 2 });
    defer tr.deinit();
    const out = try vm_mod.evalToOutput(testing.allocator, tr.gc(), source, .{});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("item-x\n", out);
    try testing.expect(tr.collections > 0);
    try tr.gc().collect();
    try testing.expectEqual(@as(usize, 0), tr.live_objects);

    var rc = gc_mod.Refcount.init(testing.allocator);
    defer rc.deinit();
    const rc_out = try vm_mod.evalToOutput(testing.allocator, rc.gc(), source, .{});
    defer testing.allocator.free(rc_out);
    try testing.expectEqualStrings("item-x\n", rc_out);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
}

test "vm: runtime errors report exact error variants and unwind leak-free" {
    try expectLoxError("print missing;", Machine.Error.UndefinedVariable);
    try expectLoxError("missing = 1;", Machine.Error.UndefinedVariable);
    try expectLoxError("class A {} var a = A(); print a.nope;", Machine.Error.UndefinedProperty);
    try expectLoxError("print -\"abc\";", Machine.Error.InvalidOperand);
    try expectLoxError("print \"a\" + 1;", Machine.Error.InvalidOperand);
    try expectLoxError("print 1 + true;", Machine.Error.InvalidOperand);
    try expectLoxError("123();", Machine.Error.NotCallable);
    try expectLoxError("1i / 0i;", Machine.Error.DivisionByZero);
    try expectLoxError("1i.mod(0i);", Machine.Error.DivisionByZero);
    try expectLoxError("1i.floor(0i);", Machine.Error.DivisionByZero);
    try expectLoxError("(0/0).floor();", Machine.Error.InvalidOperand);
    try expectLoxError("1i + \"x\";", Machine.Error.InvalidOperand);
    try expectLoxError("1i + 1;", Machine.Error.InvalidOperand);
    try expectLoxError("1 + 1i;", Machine.Error.InvalidOperand);
    try expectLoxError("1i < 1;", Machine.Error.InvalidOperand);
    try expectLoxError("1 < 1i;", Machine.Error.InvalidOperand);
    try expectLoxError("1i.mod(1);", Machine.Error.InvalidOperand);
    try expectLoxError("1i.floor(1);", Machine.Error.InvalidOperand);
    try expectLoxError("fun f(a, b) {} f(1);", Machine.Error.ArityMismatch);
    try expectLoxError("class A {} A(1);", Machine.Error.ArityMismatch);
    try expectLoxError("var x = 1; class B < x {}", Machine.Error.SuperclassMustBeClass);
    try expectLoxError("fun loop() { return loop(); } loop();", Machine.Error.StackOverflow);
}

test "env: core value classes are exposed in global namespace and clock/import do not pollute Object" {
    try expectLoxOutput(
        \\print Object;
        \\print Nil;
        \\print Boolean;
        \\print Numeric;
        \\print Number;
        \\print Integer;
        \\print Symbol;
        \\print String;
        \\print Class;
        \\print Module;
        \\class CustomObj < Object {
        \\    tag() { return "ok"; }
        \\}
        \\print CustomObj().tag();
        \\var Number = 123;
        \\print Number + 7;
    ,
        \\Object
        \\Nil
        \\Boolean
        \\Numeric
        \\Number
        \\Integer
        \\Symbol
        \\String
        \\Class
        \\Module
        \\ok
        \\130
        \\
    );

    try expectLoxError("(123).clock();", Machine.Error.UndefinedProperty);
    try expectLoxError("(123).import(\"x\");", Machine.Error.UndefinedProperty);
}

test "trace: hook observes hot function and injects GC-free C-ABI JitBlock" {
    const source =
        \\fun addOne(x) {
        \\    var r = x + 1;
        \\    return r;
        \\}
        \\var sum = 0;
        \\var i = 0;
        \\while (i < 10) {
        \\    sum = sum + addOne(i);
        \\    i = i + 1;
        \\}
        \\print sum;
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tokenizer: parse.Tokenizer = .init(source);
    const tokens = try tokenizer.tokenize(a);
    var symbols = try Symbols.init(a);
    defer symbols.deinit(a);
    var parser: parse.Parser = .init(a, tokens, &symbols);
    const stmts = try parser.parse();
    const artifact = try bytecode.Compiler.compile(a, stmts, &symbols);
    const sym_add_one = symbols.lookup("addOne").?;

    const fn_code = artifact.functions[0].code;
    var ret_pc: u32 = 0;
    var ret_reg: u32 = 0;
    for (fn_code, 0..) |op, pc| switch (op) {
        .ret => |r| {
            ret_pc = @intCast(pc);
            ret_reg = r;
            break;
        },
        else => {},
    };

    const Injector = struct {
        sym_target: Symbols.Symbol,
        ret_pc: u32,
        ret_reg: u32,
        injected: bool = false,

        var active_ret_pc: u32 = 0;
        var active_ret_reg: u32 = 0;
        var active_runs: usize = 0;

        fn jitAddOne(ctx: *Trace.JitExecCtx) callconv(.c) u32 {
            if (ctx.regs[1].kind != .number) {
                ctx.resume_pc = 0;
                ctx.exit_reason = .deopt_guard;
                return @backingInt(Trace.ExitReason.deopt_guard);
            }
            active_runs += 1;
            const x = ctx.regs[1].data.number;
            ctx.regs[active_ret_reg] = object.RawValue.fromValue(.{ .number = x + 1.0 });
            ctx.resume_pc = active_ret_pc;
            ctx.exit_reason = .ok;
            return @backingInt(Trace.ExitReason.ok);
        }

        fn onEvent(ctx: ?*anyopaque, _: *Trace, event: Trace.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (event) {
                .func_hot => |prof| {
                    if (prof.name == self.sym_target and !self.injected) {
                        active_ret_pc = self.ret_pc;
                        active_ret_reg = self.ret_reg;
                        prof.jit_block = .{
                            .entry = jitAddOne,
                            .meta = .{
                                .func_id = prof.func_id,
                                .start_pc = 0,
                                .end_pc = self.ret_pc,
                                .approx_alloc_bytes = 0,
                                .class_epoch = 0,
                                .live_in_mask = 0b10,
                                .live_out_mask = @as(u64, 1) << @intCast(self.ret_reg),
                            },
                        };
                        self.injected = true;
                    }
                },
                else => {},
            }
        }
    };

    var tr = gc_mod.Tracing.init(testing.allocator, .{});
    defer tr.deinit();

    var out_buf = Output.Buffer.init(testing.allocator);
    defer out_buf.deinit();

    Injector.active_runs = 0;
    var injector: Injector = .{ .sym_target = sym_add_one, .ret_pc = ret_pc, .ret_reg = ret_reg };

    var env = try Environment.init(testing.allocator, tr.gc(), .{
        .output = out_buf.output(),
    });
    defer env.deinit();

    var vm = Machine.init(testing.allocator, &env, .{});
    defer vm.deinit();

    var trace = try Trace.init(testing.allocator, tr.gc(), &artifact, .{
        .hot_threshold = 4,
        .hook = .{ .ctx = &injector, .onEventFn = Injector.onEvent },
    });
    defer trace.deinit();

    try vm.runWithTrace(&artifact, &symbols, &trace);
    try testing.expectEqualStrings("55\n", out_buf.slice());
    try testing.expect(injector.injected);
    try testing.expectEqual(@as(usize, 7), Injector.active_runs);
}

test "env: global space is an Object instance and supports native method registration" {
    const Setup = struct {
        fn nativeDouble(_: *Machine, receiver: Value, args: []const Value) Machine.Error!Value {
            if (args.len != 0) return error.ArityMismatch;
            return .{ .number = receiver.number * 2.0 };
        }

        fn nativeAddOne(_: *Machine, _: Value, args: []const Value) Machine.Error!Value {
            if (args.len != 1) return error.ArityMismatch;
            return .{ .number = args[0].number + 1.0 };
        }

        fn nativeStringLen(_: *Machine, receiver: Value, args: []const Value) Machine.Error!Value {
            if (args.len != 0) return error.ArityMismatch;
            return .{ .number = @floatFromInt(receiver.heap.stringBytes().len) };
        }

        fn configure(env: *Environment) Gc.Error!void {
            try env.registerMethod(env.builtinClass(.number), try env.intern("double"), nativeDouble);
            try env.registerMethod(env.builtinClass(.string), try env.intern(".len"), nativeStringLen);
            try env.registerObjectMethod(try env.intern("inc"), nativeAddOne);
            try env.defineGlobal(try env.intern("ANSWER"), .{ .number = 42 });
        }
    };

    try expectSetupOutput(
        \\123.print();
        \\"hello".print();
        \\var p = 456.print;
        \\p();
        \\print (21).double();
        \\print "ziglox".len;
        \\print inc(ANSWER);
        \\print (99).inc(10);
        \\var inc = 7;
        \\print inc;
    ,
        \\123
        \\hello
        \\456
        \\42
        \\6
        \\43
        \\11
        \\7
        \\
    , false, Setup.configure);
}

test "vm: Lox class method_missing receives Symbol for calls, getters, super, and call()" {
    try expectLoxOutput(
        \\class Base {
        \\    method_missing(sym) {
        \\        return "base:" + sym.toString();
        \\    }
        \\}
        \\class Proxy < Base {
        \\    init(tag) { this.tag = tag; }
        \\    real() { return "real:" + this.tag; }
        \\    method_missing(sym) {
        \\        return this.tag + ":" + sym.toString() + "|" + super.missing();
        \\    }
        \\}
        \\var p = Proxy("P");
        \\print p.real();
        \\print p.ghost();
        \\print p.prop;
        \\print p();
        \\
        \\class Calc {
        \\    method_missing(sym, a, b) {
        \\        if (sym == :add) return a + b;
        \\        if (sym == :mul) return a * b;
        \\        return sym;
        \\    }
        \\}
        \\var c = Calc();
        \\print c.add(3, 4);
        \\print c.mul(3, 4);
        \\print c.unknown(1, 2);
    ,
        \\real:P
        \\P:ghost|base:missing
        \\P:.prop|base:missing
        \\P:call|base:missing
        \\7
        \\12
        \\:unknown
        \\
    );

    try expectLoxError("class Empty {} Empty().method_missing();", Machine.Error.UndefinedProperty);
    try expectLoxError("class OneArg { method_missing(sym) {} } OneArg().foo(1, 2);", Machine.Error.ArityMismatch);
}

test "env: bare Environment with native method_missing on Object receives Symbol and trivializes print" {
    const Setup = struct {
        var sym_sum: Symbols.Symbol = 0;
        var sym_get_magic: Symbols.Symbol = 0;
        var sym_set_sink: Symbols.Symbol = 0;

        fn nativeMethodMissing(vm: *Machine, _: Value, args: []const Value) Machine.Error!Value {
            const sym_id = args[0].symbol;
            if (sym_id == Symbols.wellKnown(.print)) {
                try vm.env.output.write("[mm-print] ");
                try vm.env.formatValue(args[1]);
                try vm.env.output.write("\n");
                return .nil;
            }
            if (sym_id == sym_sum) {
                var acc: f64 = 0;
                for (args[1..]) |a| acc += a.number;
                return .{ .number = acc };
            }
            if (sym_id == sym_get_magic) {
                return .{ .number = 99 };
            }
            if (sym_id == sym_set_sink) {
                try vm.env.output.write("[sink] ");
                try vm.env.formatValue(args[1]);
                try vm.env.output.write("\n");
                return args[1];
            }
            return args[0];
        }

        fn configure(env: *Environment) Gc.Error!void {
            sym_sum = try env.intern("sum");
            sym_get_magic = try env.intern(".magic");
            sym_set_sink = try env.intern("=sink");
            try env.registerObjectMethod(Symbols.wellKnown(.method_missing), nativeMethodMissing);
        }
    };

    try expectSetupOutput(
        \\print sum(1, 2, 3, 4);
        \\print magic;
        \\sink = 77;
        \\print (123).anything();
        \\print (123).anything() == :anything;
    ,
        \\[mm-print] 10
        \\[mm-print] 99
        \\[sink] 77
        \\[mm-print] :anything
        \\[mm-print] true
        \\
    , true, Setup.configure);
}

test "env: overriding Object print replaces print statement behavior" {
    const Setup = struct {
        fn customPrint(vm: *Machine, _: Value, args: []const Value) Machine.Error!Value {
            if (args.len != 1) return error.ArityMismatch;
            try vm.env.output.write(">> ");
            try vm.env.formatValue(args[0]);
            try vm.env.output.write("\n");
            return .nil;
        }

        fn configure(env: *Environment) Gc.Error!void {
            try env.registerObjectMethod(Symbols.wellKnown(.print), customPrint);
        }
    };

    try expectSetupOutput(
        \\print "custom";
        \\print 1 + 2;
    ,
        \\>> custom
        \\>> 3
        \\
    , false, Setup.configure);
}

test "env: defineNativeClass and defineNativeModule construct native classes and support Lox subclassing" {
    const Setup = struct {
        var sym_x: Symbols.Symbol = 0;
        var sym_y: Symbols.Symbol = 0;

        fn vecInit(vm: *Machine, receiver: Value, args: []const Value) Machine.Error!Value {
            if (args.len != 2) return error.ArityMismatch;
            try vm.env.setField(receiver.heap, sym_x, args[0]);
            try vm.env.setField(receiver.heap, sym_y, args[1]);
            return vm.retain(receiver);
        }

        fn vecLen2(vm: *Machine, receiver: Value, args: []const Value) Machine.Error!Value {
            if (args.len != 0) return error.ArityMismatch;
            const x = vm.env.getField(receiver.heap, sym_x).?.number;
            const y = vm.env.getField(receiver.heap, sym_y).?.number;
            return .{ .number = x * x + y * y };
        }

        fn mathSquare(_: *Machine, _: Value, args: []const Value) Machine.Error!Value {
            if (args.len != 1) return error.ArityMismatch;
            return .{ .number = args[0].number * args[0].number };
        }

        fn configure(env: *Environment) Gc.Error!void {
            sym_x = try env.intern("x");
            sym_y = try env.intern("y");
            _ = try env.defineNativeClass(try env.intern("Vec2"), null, &.{
                .{ .selector = Symbols.wellKnown(.init), .func = vecInit },
                .{ .selector = try env.intern("len2"), .func = vecLen2 },
            });
            _ = try env.defineNativeModule(try env.intern("Math"), &.{
                .{ .selector = try env.intern("square"), .func = mathSquare },
            });
        }
    };

    try expectSetupOutput(
        \\var v = Vec2(3, 4);
        \\print v;
        \\print v.len2();
        \\print Math.square(7);
        \\
        \\class LabeledVec < Vec2 {
        \\    init(x, y, label) {
        \\        super.init(x, y);
        \\        this.label = label;
        \\    }
        \\    describe() {
        \\        return this.label + ":" + :ok.toString();
        \\    }
        \\}
        \\var lv = LabeledVec(6, 8, "pt");
        \\print lv.len2();
        \\print lv.describe();
    ,
        \\Vec2 instance
        \\25
        \\49
        \\100
        \\pt:ok
        \\
    , false, Setup.configure);
}

test "import: isolated module scope, caching, .lox fallback, nested relative paths, and cross-unit PIC" {
    const runCheck = struct {
        fn check(gc: Gc) !void {
            var files = Loader.MemoryMap.init(testing.allocator);
            defer files.deinit();

            try files.put("pkg/math.lox",
                \\print "load:math";
                \\var SCALE = 10;
                \\fun op(x) {
                \\    return x * SCALE;
                \\}
                \\class Vec {
                \\    init(x, y) { this.x = x; this.y = y; }
                \\    sum() { return this.x + this.y; }
                \\}
            );
            try files.put("pkg/alt.lox",
                \\print "load:alt";
                \\var BIAS = 100;
                \\fun op(x, y) {
                \\    return x + y + BIAS;
                \\}
            );
            try files.put("pkg/sub/geom.lox",
                \\print "load:geom";
                \\var math = import("../math");
                \\fun scaled(v) {
                \\    return math.op(v);
                \\}
                \\fun lazyExtra() {
                \\    var ex = import("./extra");
                \\    return ex.badge.toString();
                \\}
            );
            try files.put("pkg/sub/extra.lox",
                \\print "load:extra";
                \\var badge = :lazy_ok;
            );

            const entry_source =
                \\var m1 = import("../pkg/math.lox");
                \\var m2 = import("../pkg/math");
                \\print m1 == m2;
                \\print m1;
                \\var g = import("../pkg/sub/geom");
                \\print g.scaled(7);
                \\var v = m1.Vec(3, 4);
                \\print v.sum();
                \\
                \\var a = import("../pkg/alt");
                \\// Exercise cross-unit closure dispatch at the same call site (both func_index == 0, different arity/unit).
                \\fun apply1(f, x) { return f(x); }
                \\fun apply2(f, x, y) { return f(x, y); }
                \\var total = 0;
                \\var i = 0;
                \\while (i < 6) {
                \\    total = total + apply1(m1.op, i) + apply2(a.op, i, 1);
                \\    i = i + 1;
                \\}
                \\print total;
                \\print g.lazyExtra();
                \\print g.lazyExtra();
            ;

            const out = try vm_mod.evalToOutput(testing.allocator, gc, entry_source, .{
                .env = .{ .loader = files.loader() },
                .origin_path = "app/main.lox",
            });
            defer testing.allocator.free(out);

            try testing.expectEqualStrings(
                \\load:math
                \\true
                \\Module instance
                \\load:geom
                \\70
                \\7
                \\load:alt
                \\771
                \\load:extra
                \\lazy_ok
                \\lazy_ok
                \\
            , out);
        }
    }.check;

    {
        var rc = gc_mod.Refcount.init(testing.allocator);
        defer rc.deinit();
        try runCheck(rc.gc());
        try testing.expectEqual(@as(usize, 0), rc.live_objects);
    }
    {
        var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512, .growth_factor = 2 });
        defer tr.deinit();
        try runCheck(tr.gc());
        try tr.gc().collect();
        try testing.expectEqual(@as(usize, 0), tr.live_objects);
    }
}

test "import: enforces isolation, detects cycles, reports diagnostics, and unwinds leak-free" {
    const runCase = struct {
        fn checkErr(
            files: *const Loader.MemoryMap,
            source: []const u8,
            origin: ?[]const u8,
            expected_err: anyerror,
            expected_diag_substr: ?[]const u8,
        ) !void {
            {
                var rc = gc_mod.Refcount.init(testing.allocator);
                defer rc.deinit();
                {
                    var env = try Environment.init(testing.allocator, rc.gc(), .{ .loader = files.loader() });
                    defer env.deinit();
                    var vm = Machine.init(testing.allocator, &env, .{});
                    defer vm.deinit();
                    try testing.expectError(expected_err, vm.eval(source, origin));
                    if (expected_diag_substr) |sub| {
                        try testing.expect(env.last_diagnostic != null);
                        try testing.expect(std.mem.indexOf(u8, env.last_diagnostic.?, sub) != null);
                    }
                }
                try testing.expectEqual(@as(usize, 0), rc.live_objects);
            }
            {
                var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512 });
                defer tr.deinit();
                {
                    var env = try Environment.init(testing.allocator, tr.gc(), .{ .loader = files.loader() });
                    defer env.deinit();
                    var vm = Machine.init(testing.allocator, &env, .{});
                    defer vm.deinit();
                    try testing.expectError(expected_err, vm.eval(source, origin));
                    if (expected_diag_substr) |sub| {
                        try testing.expect(env.last_diagnostic != null);
                        try testing.expect(std.mem.indexOf(u8, env.last_diagnostic.?, sub) != null);
                    }
                }
                try tr.gc().collect();
                try testing.expectEqual(@as(usize, 0), tr.live_objects);
            }
        }
    }.checkErr;

    var files = Loader.MemoryMap.init(testing.allocator);
    defer files.deinit();

    try files.put("isolated.lox", "var secret = 99;\n");
    try files.put("bad.lox", "var x = ;\n");
    try files.put("cycle_a.lox", "var b = import(\"cycle_b\");\n");
    try files.put("cycle_b.lox", "var a = import(\"cycle_a\");\n");
    try files.put("back_to_entry.lox", "var m = import(\"entry\");\n");
    try files.put("runtime_fail.lox", "var partial = 1;\nnope_undef();\n");

    // Argument validation.
    try runCase(&files, "import();", null, Machine.Error.ArityMismatch, null);
    try runCase(&files, "import(\"a\", \"b\");", null, Machine.Error.ArityMismatch, null);
    try runCase(&files, "import(123);", null, Machine.Error.InvalidOperand, null);
    try runCase(&files, "import(\"\");", null, Machine.Error.ImportError, "empty");
    try runCase(&files, "import(\"missing_mod\");", null, Machine.Error.ImportError, "missing_mod");

    // Syntax error inside imported module records file:line:col diagnostic.
    try runCase(&files, "import(\"bad\");", null, Machine.Error.ImportError, "bad.lox:1:");

    // Scope isolation: module globals do not leak into caller, and `env` globals do not leak onto module properties.
    try runCase(&files, "var m = import(\"isolated\"); print secret;", null, Machine.Error.UndefinedVariable, null);
    try runCase(&files, "var m = import(\"isolated\"); print m.System;", null, Machine.Error.UndefinedProperty, null);

    // Direct, indirect, and entry-file circular imports.
    try runCase(&files, "import(\"cycle_a\");", null, Machine.Error.CircularImport, null);
    try runCase(&files, "import(\"back_to_entry\");", "entry.lox", Machine.Error.CircularImport, null);

    // Runtime error inside imported module unwinds cleanly without poisoning `.loading` state.
    try runCase(&files, "import(\"runtime_fail\");", null, Machine.Error.UndefinedVariable, null);
}

test "eval, instance_eval, and class_eval support metaprogramming, super, closures, and PIC invalidation" {
    try expectLoxOutput(
        \\// 1. eval: trailing expressions, heap returns, top-level return, global/object scope
        \\print eval("");
        \\print eval("1 + 2 * 3");
        \\print eval("var g = 10; g * 4;");
        \\print g;
        \\print eval("if (g == 10) return :early.toString() + :_ok.toString(); 0");
        \\var f = eval("fun inc(x) { return x + g; } inc");
        \\print f(5);
        \\
        \\class Sandbox {}
        \\var sb = Sandbox();
        \\print eval("var secret = 77; secret + 3", sb);
        \\print sb.secret;
        \\
        \\// 2. instance_eval: binds `this`, works on instances & primitives, keeps locals private
        \\class Box {
        \\    init(v) { this.v = v; }
        \\}
        \\var b = Box(6);
        \\print b.instance_eval("var k = 7; this.v * k");
        \\var getter = b.instance_eval("var tag = :v.toString(); fun read() { return tag + :_ok.toString(); } read");
        \\print getter();
        \\print (21).instance_eval("this * 2");
        \\print "zig".instance_eval("this + :lox.toString()");
        \\
        \\// 3. class_eval: built-in classes, user classes, shorthand & fun syntax, super, PIC invalidation
        \\Number.class_eval("double() { return this * 2; } fun triple() { return this * 3; }");
        \\print (10).double();
        \\print (10).triple();
        \\
        \\var bang = "!";
        \\String.class_eval("shout() { return this + bang; }");
        \\print "hi".shout();
        \\
        \\class Base {
        \\    greet() { return "base"; }
        \\}
        \\class Sub < Base {
        \\    val() { return 1; }
        \\}
        \\// Warm up PIC cache on Sub.val before monkey-patching via class_eval.
        \\var s = Sub();
        \\var acc = 0;
        \\var i = 0;
        \\while (i < 5) {
        \\    acc = acc + s.val();
        \\    i = i + 1;
        \\}
        \\print acc;
        \\
        \\Sub.class_eval("
        \\    var bonus = 10;
        \\    val() { return 2 + bonus; }
        \\    greet() { return super.greet() + :_sub.toString(); }
        \\");
        \\print s.val();
        \\print s.greet();
    ,
        \\nil
        \\7
        \\40
        \\10
        \\early_ok
        \\15
        \\80
        \\77
        \\42
        \\v_ok
        \\42
        \\ziglox
        \\20
        \\30
        \\hi!
        \\5
        \\12
        \\base_sub
        \\
    );
}

test "eval, instance_eval, and class_eval report errors cleanly and unwind leak-free" {
    try expectLoxError("eval();", Machine.Error.ArityMismatch);
    try expectLoxError("eval(123);", Machine.Error.InvalidOperand);
    try expectLoxError("eval(\"1\", 123);", Machine.Error.InvalidOperand);
    try expectLoxError("eval(\"var x = ;\");", Machine.Error.EvalError);
    try expectLoxError("eval(\"this;\");", Machine.Error.EvalError);
    try expectLoxError("eval(\"nope_undef\");", Machine.Error.UndefinedVariable);
    try expectLoxError("(123).eval(\"1\");", Machine.Error.UndefinedProperty);
    try expectLoxError("(123).class_eval(\"1\");", Machine.Error.UndefinedProperty);
    try expectLoxError("(123).instance_eval(456);", Machine.Error.InvalidOperand);
    try expectLoxError("Object.class_eval(\"m() { return super.x; }\");", Machine.Error.EvalError);
    // instance_eval locals must not leak into global scope.
    try expectLoxError("(1).instance_eval(\"var hidden = 9; hidden\"); print hidden;", Machine.Error.UndefinedVariable);
    // class_eval locals must not leak into global scope.
    try expectLoxError("class C {} C.class_eval(\"var priv = 9; m() { return priv; }\"); print priv;", Machine.Error.UndefinedVariable);
    // eval(code, sb) defines globals on `sb`, not on root global_object.
    try expectLoxError("class S {} var s = S(); eval(\"var only_in_s = 1;\", s); print only_in_s;", Machine.Error.UndefinedVariable);
}

test "eval inside imported module inherits module scope and source_dir for relative import" {
    const runCheck = struct {
        fn check(gc: Gc) !void {
            var files = Loader.MemoryMap.init(testing.allocator);
            defer files.deinit();

            try files.put("pkg/leaf.lox", "var val = 99;\n");
            try files.put("pkg/host.lox",
                \\var base = 1;
                \\fun runEval() {
                \\    return eval("base + import(:leaf.toString()).val");
                \\}
            );

            const out = try vm_mod.evalToOutput(testing.allocator, gc,
                \\var h = import("pkg/host");
                \\print h.runEval();
            , .{ .env = .{ .loader = files.loader() } });
            defer testing.allocator.free(out);
            try testing.expectEqualStrings("100\n", out);
        }
    }.check;

    {
        var rc = gc_mod.Refcount.init(testing.allocator);
        defer rc.deinit();
        try runCheck(rc.gc());
        try testing.expectEqual(@as(usize, 0), rc.live_objects);
    }
    {
        var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512, .growth_factor = 2 });
        defer tr.deinit();
        try runCheck(tr.gc());
        try tr.gc().collect();
        try testing.expectEqual(@as(usize, 0), tr.live_objects);
    }
}
