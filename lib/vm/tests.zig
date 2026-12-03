//! Zig-level VM tests covering behaviors outside pure `.lox` suites (`tests/lox/`, `tests/ext/`):
//! GC leak/collection invariants, exact `Machine.Error` variants, `--no-trace` + explicit GC
//! closure survival, multi-eval error recovery & OOM unwind poisoning, `Environment` native
//! host registration, `initBare`/`init` OOM safety, same-pool symbol sharing, and `MemoryMap`
//! import error/diagnostic invariants.

const std = @import("std");
const Symbols = @import("../Symbols.zig");
const Gc = @import("../value/Gc.zig");
const gc_mod = @import("../gc.zig");
const vm_mod = @import("../vm.zig");

const Environment = vm_mod.Environment;
const Machine = vm_mod.Machine;
const Loader = vm_mod.Loader;
const Output = vm_mod.Output;
const Value = vm_mod.Value;
const testing = std.testing;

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
    vm_opts: Machine.Options,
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

    var vm = Machine.init(gpa, &env, vm_opts);
    defer vm.deinit();

    try vm.eval(source, null);
    return buf.bytes.toOwnedSlice(gpa);
}

fn expectSetupOutput(
    source: []const u8,
    expected: []const u8,
    bare_env: bool,
    vm_opts: Machine.Options,
    setupFn: *const fn (env: *Environment) Gc.Error!void,
) !void {
    {
        var rc = gc_mod.Refcount.init(testing.allocator);
        defer rc.deinit();
        const out = try evalWithEnvSetup(testing.allocator, rc.gc(), source, bare_env, vm_opts, setupFn);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(expected, out);
        try testing.expectEqual(@as(usize, 0), rc.live_objects);
    }
    {
        var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512, .growth_factor = 2 });
        defer tr.deinit();
        const out = try evalWithEnvSetup(testing.allocator, tr.gc(), source, bare_env, vm_opts, setupFn);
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
    try expectLoxError("(123).clock();", Machine.Error.UndefinedProperty);
    try expectLoxError("(123).import(\"x\");", Machine.Error.UndefinedProperty);
    try expectLoxError("class Empty {} Empty().method_missing();", Machine.Error.UndefinedProperty);
    try expectLoxError("class OneArg { method_missing(sym) {} } OneArg().foo(1, 2);", Machine.Error.ArityMismatch);

    // eval / instance_eval / class_eval exact error variants & scope isolation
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
    try expectLoxError("(1).instance_eval(\"var hidden = 9; hidden\"); print hidden;", Machine.Error.UndefinedVariable);
    try expectLoxError("class C {} C.class_eval(\"var priv = 9; m() { return priv; }\"); print priv;", Machine.Error.UndefinedVariable);
    try expectLoxError("class S {} var s = S(); eval(\"var only_in_s = 1;\", s); print only_in_s;", Machine.Error.UndefinedVariable);
}

test "vm: active closure survives self-replacement under --no-trace and explicit collect" {
    const Setup = struct {
        fn forceGC(vm: *Machine, _: Value, args: []const Value) Machine.Error!Value {
            if (args.len != 0) return error.ArityMismatch;
            try vm.env.gc.collect();
            return .nil;
        }

        fn configure(env: *Environment) Gc.Error!void {
            try env.defineGlobalNative(try env.intern("forceGC"), forceGC);
        }
    };

    try expectSetupOutput(
        \\class C {}
        \\var replacement = "m() { return 0; }";
        \\C.class_eval("var held = 41; m() { C.class_eval(replacement); forceGC(); return held; }");
        \\print C().m();
        \\print C().m();
    ,
        "41\n0\n",
        false,
        .{ .enable_trace = false },
        Setup.configure,
    );
}

test "vm: error unwind closes escaped upvalues and poisons environment on unwind OOM" {
    // 1. Normal runtime error unwind closes open upvalues identically to normal return.
    inline for (.{ true, false }) |use_rc| {
        var rc: gc_mod.Refcount = undefined;
        var tr: gc_mod.Tracing = undefined;
        const gc = if (use_rc) blk: {
            rc = gc_mod.Refcount.init(testing.allocator);
            break :blk rc.gc();
        } else blk: {
            tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512, .growth_factor = 2 });
            break :blk tr.gc();
        };
        defer if (use_rc) rc.deinit() else tr.deinit();

        var out = Output.Buffer.init(testing.allocator);
        defer out.deinit();
        {
            var env = try Environment.init(testing.allocator, gc, .{ .output = out.output() });
            defer env.deinit();
            var vm = Machine.init(testing.allocator, &env, .{});
            defer vm.deinit();

            try testing.expectError(Machine.Error.UndefinedVariable, vm.eval(
                \\var saved;
                \\fun build() {
                \\    var n = 42;
                \\    var text = "ke" + "pt";
                \\    fun read() { print n; print text; }
                \\    saved = read;
                \\    missing;
                \\}
                \\build();
            , null));
            try testing.expect(!env.poisoned);

            if (!use_rc) try gc.collect();
            try vm.eval("saved();", null);
            try testing.expectEqualStrings("42\nkept\n", out.slice());
        }
        if (use_rc) {
            try testing.expectEqual(@as(usize, 0), rc.live_objects);
        } else {
            try gc.collect();
            try testing.expectEqual(@as(usize, 0), tr.live_objects);
        }
    }

    // 2. OOM while attaching a heap upvalue edge during unwind propagates OutOfMemory,
    //    poisons the Environment so subsequent executions refuse to run, and never leaks.
    const OomHook = struct {
        var target: ?*testing.FailingAllocator = null;

        fn armAndFail(_: *Machine, _: Value, _: []const Value) Machine.Error!Value {
            const fa = target.?;
            fa.fail_index = fa.alloc_index;
            return error.UndefinedVariable;
        }
    };

    var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    OomHook.target = &fa;
    defer OomHook.target = null;

    var rc = gc_mod.Refcount.init(fa.allocator());
    defer rc.deinit();
    {
        var env = try Environment.init(testing.allocator, rc.gc(), .{});
        defer env.deinit();
        try env.defineGlobalNative(try env.intern("armAndFail"), OomHook.armAndFail);
        var vm = Machine.init(testing.allocator, &env, .{});
        defer vm.deinit();

        try testing.expectError(error.OutOfMemory, vm.eval(
            \\var saved;
            \\fun build() {
            \\    var n = 42;
            \\    var text = "ke" + "pt";
            \\    fun read() { print n; print text; }
            \\    saved = read;
            \\    armAndFail();
            \\}
            \\build();
        , null));
        try testing.expect(env.poisoned);

        fa.fail_index = std.math.maxInt(usize);
        try testing.expectError(Machine.Error.EnvironmentPoisoned, vm.eval("saved();", null));
    }
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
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
    , false, .{}, Setup.configure);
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
    , true, .{}, Setup.configure);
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
    , false, .{}, Setup.configure);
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
    , false, .{}, Setup.configure);
}

test "env: initBare and init OOM failures unwind without double-free or leaks" {
    inline for (.{ true, false }) |full_init| {
        inline for (.{ true, false }) |use_rc| {
            var fail_idx: usize = 0;
            while (fail_idx < 300) : (fail_idx += 1) {
                var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_idx });
                var rc: gc_mod.Refcount = undefined;
                var tr: gc_mod.Tracing = undefined;
                const gc = if (use_rc) blk: {
                    rc = gc_mod.Refcount.init(fa.allocator());
                    break :blk rc.gc();
                } else blk: {
                    tr = gc_mod.Tracing.init(fa.allocator(), .{});
                    break :blk tr.gc();
                };
                defer if (use_rc) rc.deinit() else tr.deinit();

                const res = if (full_init)
                    Environment.init(fa.allocator(), gc, .{})
                else
                    Environment.initBare(fa.allocator(), gc, .{});

                if (res) |*env_val| {
                    var env = env_val.*;
                    env.deinit();
                    if (use_rc) {
                        try testing.expectEqual(@as(usize, 0), rc.live_objects);
                    } else {
                        try gc.collect();
                        try testing.expectEqual(@as(usize, 0), tr.live_objects);
                    }
                    break;
                } else |err| {
                    try testing.expectEqual(error.OutOfMemory, err);
                    if (use_rc) {
                        try testing.expectEqual(@as(usize, 0), rc.live_objects);
                    } else {
                        try gc.collect();
                        try testing.expectEqual(@as(usize, 0), tr.live_objects);
                    }
                }
            }
            try testing.expect(fail_idx < 300);
        }
    }
}

test "env: repeated dynamic eval shares same-pool symbol map without per-unit duplication" {
    var rc = gc_mod.Refcount.init(testing.allocator);
    defer rc.deinit();
    {
        var env = try Environment.init(testing.allocator, rc.gc(), .{});
        defer env.deinit();
        var vm = Machine.init(testing.allocator, &env, .{});
        defer vm.deinit();

        for (0..20) |i| {
            var src_buf: [64]u8 = undefined;
            const src = std.fmt.bufPrint(&src_buf, "var sym_{d} = {d}; sym_{d};", .{ i, i * 2, i }) catch unreachable;
            try vm.eval(src, null);
        }
        try vm.eval("eval(\"var dyn_final = sym_19 + 4;\");", null);

        try testing.expectEqual(@as(usize, 22), env.units.items.len);
        for (env.units.items) |u| {
            try testing.expect(u.sym_map == null);
        }
        try testing.expectEqual(env.symbols.count(), env.symbols.resolved.items.len);
        try testing.expectEqual(@as(f64, 42.0), env.getGlobal(env.lookupSymbol("dyn_final").?).?.number);
    }
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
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
            inline for (.{ true, false }) |use_rc| {
                var rc: gc_mod.Refcount = undefined;
                var tr: gc_mod.Tracing = undefined;
                const gc = if (use_rc) blk: {
                    rc = gc_mod.Refcount.init(testing.allocator);
                    break :blk rc.gc();
                } else blk: {
                    tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512 });
                    break :blk tr.gc();
                };
                defer if (use_rc) rc.deinit() else tr.deinit();
                {
                    var env = try Environment.init(testing.allocator, gc, .{ .loader = files.loader() });
                    defer env.deinit();
                    var vm = Machine.init(testing.allocator, &env, .{});
                    defer vm.deinit();
                    try testing.expectError(expected_err, vm.eval(source, origin));
                    if (expected_diag_substr) |sub| {
                        try testing.expect(env.last_diagnostic != null);
                        try testing.expect(std.mem.indexOf(u8, env.last_diagnostic.?, sub) != null);
                    }
                }
                if (use_rc) {
                    try testing.expectEqual(@as(usize, 0), rc.live_objects);
                } else {
                    try gc.collect();
                    try testing.expectEqual(@as(usize, 0), tr.live_objects);
                }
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

    try runCase(&files, "import();", null, Machine.Error.ArityMismatch, null);
    try runCase(&files, "import(\"a\", \"b\");", null, Machine.Error.ArityMismatch, null);
    try runCase(&files, "import(123);", null, Machine.Error.InvalidOperand, null);
    try runCase(&files, "import(\"\");", null, Machine.Error.ImportError, "empty");
    try runCase(&files, "import(\"missing_mod\");", null, Machine.Error.ImportError, "missing_mod");
    try runCase(&files, "import(\"bad\");", null, Machine.Error.ImportError, "bad.lox:1:");
    try runCase(&files, "var m = import(\"isolated\"); print secret;", null, Machine.Error.UndefinedVariable, null);
    try runCase(&files, "var m = import(\"isolated\"); print m.System;", null, Machine.Error.UndefinedProperty, null);
    try runCase(&files, "import(\"cycle_a\");", null, Machine.Error.CircularImport, null);
    try runCase(&files, "import(\"back_to_entry\");", "entry.lox", Machine.Error.CircularImport, null);
    try runCase(&files, "import(\"runtime_fail\");", null, Machine.Error.UndefinedVariable, null);
}
