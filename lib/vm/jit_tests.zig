//! Zig-level tests for the C-ABI GC-free `JitBlock` injection boundary:
//! hot-function hook injection, RC-safe two-phase live-out commits (including
//! heap register swaps and OOM rollback), and the unified 5-state `ExitReason`
//! recovery protocol across send-site stubs and function entries.

const std = @import("std");
const parse = @import("../parse.zig");
const bytecode = @import("../bytecode.zig");
const Symbols = @import("../Symbols.zig");
const gc_mod = @import("../gc.zig");
const vm_mod = @import("../vm.zig");

const Environment = vm_mod.Environment;
const Machine = vm_mod.Machine;
const Trace = vm_mod.Trace;
const Output = vm_mod.Output;
const object = vm_mod.object;
const testing = std.testing;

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

test "trace: JIT live-out commit safely swaps heap registers under Refcount and rolls back on OOM" {
    const swapJit = struct {
        fn run(ctx: *Trace.JitExecCtx) callconv(.c) u32 {
            const tmp = ctx.regs[0];
            ctx.regs[0] = ctx.regs[1];
            ctx.regs[1] = tmp;
            ctx.resume_pc = 0;
            ctx.exit_reason = .ok;
            return @backingInt(Trace.ExitReason.ok);
        }
    }.run;

    const dummy_code = [_]bytecode.Bytecode{.{ .ret = 0 }};
    const block: Trace.JitBlock = .{
        .entry = swapJit,
        .meta = .{
            .func_id = 0,
            .start_pc = 0,
            .end_pc = 1,
            .live_in_mask = 0b11,
            .live_out_mask = 0b11,
        },
    };

    // 1. Both Refcount and Tracing swap sole-owned heap strings without UAF or leaks.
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
            var env = try Environment.init(testing.allocator, gc, .{});
            defer env.deinit();
            var vm = Machine.init(testing.allocator, &env, .{});
            defer vm.deinit();

            try vm.pushFrame(.{ .code = &dummy_code, .base = 0, .reg_count = 2 });
            const s0 = try gc.internString("jit_swap_a");
            try vm.writeReg(0, .{ .heap = s0 });
            gc.deref(null, s0);

            const s1 = try gc.internString("jit_swap_b");
            try vm.writeReg(1, .{ .heap = s1 });
            gc.deref(null, s1);

            const outcome = try vm.tryInvokeJitBlock(block, 0, &.{}, null);
            try testing.expectEqual(Machine.JitOutcome.resumed, outcome);
            try testing.expectEqualStrings("jit_swap_b", vm.regs.items[0].heap.stringBytes());
            try testing.expectEqualStrings("jit_swap_a", vm.regs.items[1].heap.stringBytes());
            if (!use_rc) try gc.collect();
            try testing.expectEqualStrings("jit_swap_b", vm.regs.items[0].heap.stringBytes());
            try testing.expectEqualStrings("jit_swap_a", vm.regs.items[1].heap.stringBytes());
        }
        if (use_rc) {
            try testing.expectEqual(@as(usize, 0), rc.live_objects);
        } else {
            try gc.collect();
            try testing.expectEqual(@as(usize, 0), tr.live_objects);
        }
    }

    // 2. OOM during Phase 1 pre-retain rolls back cleanly and leaves registers untouched.
    const replaceWithFresh = struct {
        var fresh0: *object.GcObject = undefined;
        var fresh1: *object.GcObject = undefined;

        fn run(ctx: *Trace.JitExecCtx) callconv(.c) u32 {
            ctx.regs[0] = object.RawValue.fromValue(.{ .heap = fresh0 });
            ctx.regs[1] = object.RawValue.fromValue(.{ .heap = fresh1 });
            ctx.resume_pc = 0;
            ctx.exit_reason = .ok;
            return @backingInt(Trace.ExitReason.ok);
        }
    };

    var hit_oom = false;
    var fail_after: usize = 0;
    while (fail_after < 64) : (fail_after += 1) {
        var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
        var rc = gc_mod.Refcount.init(fa.allocator());
        defer rc.deinit();
        const gc = rc.gc();

        {
            var env = try Environment.init(testing.allocator, gc, .{});
            defer env.deinit();
            var vm = Machine.init(testing.allocator, &env, .{});
            defer vm.deinit();

            try vm.pushFrame(.{ .code = &dummy_code, .base = 0, .reg_count = 2 });
            const orig0 = try gc.internString("orig_0");
            try vm.writeReg(0, .{ .heap = orig0 });
            gc.deref(null, orig0);

            const orig1 = try gc.internString("orig_1");
            try vm.writeReg(1, .{ .heap = orig1 });
            gc.deref(null, orig1);

            const f0 = try gc.internString("fresh_0");
            defer gc.deref(null, f0);
            const f1 = try gc.internString("fresh_1");
            defer gc.deref(null, f1);
            replaceWithFresh.fresh0 = f0;
            replaceWithFresh.fresh1 = f1;

            var padding: [32]*object.GcObject = undefined;
            for (&padding, 0..) |*slot, idx| {
                var name_buf: [16]u8 = undefined;
                const name = std.fmt.bufPrint(&name_buf, "pad_{d}", .{idx}) catch unreachable;
                slot.* = try gc.internString(name);
            }
            defer for (padding) |p| gc.deref(null, p);

            const pad_root_count = fail_after % padding.len;
            for (padding[0..pad_root_count]) |p| try gc.ref(gc.root, p);
            defer for (padding[0..pad_root_count]) |p| gc.deref(gc.root, p);

            fa.fail_index = fa.alloc_index;
            const res = vm.tryInvokeJitBlock(.{
                .entry = replaceWithFresh.run,
                .meta = block.meta,
            }, 0, &.{}, null);
            fa.fail_index = std.math.maxInt(usize);

            if (res) |_| {} else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expectEqualStrings("orig_0", vm.regs.items[0].heap.stringBytes());
                try testing.expectEqualStrings("orig_1", vm.regs.items[1].heap.stringBytes());
                try testing.expectEqual(@as(u64, 1), f0.head.gc_word);
                try testing.expectEqual(@as(u64, 1), f1.head.gc_word);
                hit_oom = true;
            }
        }
        try testing.expectEqual(@as(usize, 0), rc.live_objects);
        if (hit_oom) break;
    }
    try testing.expect(hit_oom);
}

test "trace: JIT exit protocol handles all ExitReason variants consistently across site stubs and function entries" {
    var symbols = try Symbols.init(testing.allocator);
    defer symbols.deinit(testing.allocator);
    const sym_result = try symbols.intern(testing.allocator, "result");

    const code = [_]bytecode.Bytecode{
        .{ .load_const = .{ .dst = 1, .index = 0 } }, // pc=0: R1 = 1
        .{ .load_const = .{ .dst = 2, .index = 1 } }, // pc=1: R2 = 2
        .{ .send = .{ .dst = 3, .base = 1, .message = Symbols.op(.add), .argc = 1 } }, // pc=2: R3 = R1 + R2
        .{ .define_global = .{ .name = sym_result, .src = 3 } }, // pc=3: result = R3
        .{ .ret = 3 }, // pc=4: ret R3
    };
    const consts = [_]bytecode.Compiler.Constant{
        .{ .number = 1.0 },
        .{ .number = 2.0 },
    };
    const artifact: bytecode.Compiler.Artifact = .{
        .code = &code,
        .constants = &consts,
        .functions = &.{},
    };

    const runStubCase = struct {
        fn run(
            art: *const bytecode.Compiler.Artifact,
            syms: *const Symbols,
            stub_fn: Trace.JitBlockFn,
            live_in: u64,
            live_out: u64,
        ) !f64 {
            var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 256 });
            defer tr.deinit();
            const gc = tr.gc();
            var val: f64 = 0;
            {
                var env = try Environment.init(testing.allocator, gc, .{});
                defer env.deinit();
                var vm = Machine.init(testing.allocator, &env, .{});
                defer vm.deinit();
                var trace = try Trace.init(testing.allocator, gc, art, .{});
                defer trace.deinit();
                trace.siteAt(0, 2).?.jit_stub = .{
                    .entry = stub_fn,
                    .meta = .{
                        .func_id = 0,
                        .start_pc = 2,
                        .end_pc = 3,
                        .class_epoch = env.class_epoch,
                        .live_in_mask = live_in,
                        .live_out_mask = live_out,
                    },
                };
                try vm.runWithTrace(art, syms, &trace);
                val = env.getGlobal(env.lookupSymbol("result").?).?.number;
            }
            try gc.collect();
            try testing.expectEqual(@as(usize, 0), tr.live_objects);
            return val;
        }
    }.run;

    // 1. need_slowpath with resume_pc = 3 commits R3=99 and skips pc=2.
    const slowpathAdvance = struct {
        fn run(ctx: *Trace.JitExecCtx) callconv(.c) u32 {
            ctx.regs[3] = object.RawValue.fromValue(.{ .number = 99.0 });
            ctx.resume_pc = 3;
            ctx.exit_reason = .need_slowpath;
            return @backingInt(Trace.ExitReason.need_slowpath);
        }
    }.run;
    try testing.expectEqual(@as(f64, 99.0), try runStubCase(&artifact, &symbols, slowpathAdvance, 0b0110, 0b1000));

    // 2. need_slowpath with resume_pc = cur_ip (2) commits updated R1=10 and falls back to pc=2 once.
    const slowpathSamePc = struct {
        var calls: usize = 0;
        fn run(ctx: *Trace.JitExecCtx) callconv(.c) u32 {
            calls += 1;
            ctx.regs[1] = object.RawValue.fromValue(.{ .number = 10.0 });
            ctx.resume_pc = 2;
            ctx.exit_reason = .need_slowpath;
            return @backingInt(Trace.ExitReason.need_slowpath);
        }
    };
    slowpathSamePc.calls = 0;
    try testing.expectEqual(@as(f64, 12.0), try runStubCase(&artifact, &symbols, slowpathSamePc.run, 0b0110, 0b0010));
    try testing.expectEqual(@as(usize, 1), slowpathSamePc.calls);

    // 3. deopt_guard at send-site does NOT commit clobbered live-out and runs pc=2 exactly once.
    const deoptStub = struct {
        var calls: usize = 0;
        fn run(ctx: *Trace.JitExecCtx) callconv(.c) u32 {
            calls += 1;
            ctx.regs[1] = object.RawValue.fromValue(.{ .number = 999.0 });
            ctx.resume_pc = 2;
            ctx.exit_reason = .deopt_guard;
            return @backingInt(Trace.ExitReason.deopt_guard);
        }
    };
    deoptStub.calls = 0;
    try testing.expectEqual(@as(f64, 3.0), try runStubCase(&artifact, &symbols, deoptStub.run, 0b0110, 0b0010));
    try testing.expectEqual(@as(usize, 1), deoptStub.calls);

    // 4. need_alloc commits live-out, runs safepoint, and resumes at resume_pc = 3.
    const needAllocStub = struct {
        fn run(ctx: *Trace.JitExecCtx) callconv(.c) u32 {
            ctx.regs[3] = object.RawValue.fromValue(.{ .number = 77.0 });
            ctx.resume_pc = 3;
            ctx.exit_reason = .need_alloc;
            return @backingInt(Trace.ExitReason.need_alloc);
        }
    }.run;
    try testing.expectEqual(@as(f64, 77.0), try runStubCase(&artifact, &symbols, needAllocStub, 0b0110, 0b1000));

    // 5. runtime_error propagates both generic JitRuntimeError and specific Machine.Error variants.
    const errGenericStub = struct {
        fn run(ctx: *Trace.JitExecCtx) callconv(.c) u32 {
            ctx.exit_reason = .runtime_error;
            ctx.runtime_error = .none;
            return @backingInt(Trace.ExitReason.runtime_error);
        }
    }.run;
    const errDivZeroStub = struct {
        fn run(ctx: *Trace.JitExecCtx) callconv(.c) u32 {
            ctx.exit_reason = .runtime_error;
            ctx.runtime_error = .division_by_zero;
            return @backingInt(Trace.ExitReason.runtime_error);
        }
    }.run;
    try testing.expectError(Machine.Error.JitRuntimeError, runStubCase(&artifact, &symbols, errGenericStub, 0b0110, 0b1000));
    try testing.expectError(Machine.Error.DivisionByZero, runStubCase(&artifact, &symbols, errDivZeroStub, 0b0110, 0b1000));

    // 6. Function-entry deopt_guard does not clobber registers and runtime_error propagates cleanly.
    const fn_code = [_]bytecode.Bytecode{
        .{ .move = .{ .dst = 2, .src = 1 } },
        .{ .ret = 2 },
    };
    const call_code = [_]bytecode.Bytecode{
        .{ .make_closure = .{ .dst = 1, .function = 0 } },
        .{ .load_const = .{ .dst = 2, .index = 0 } },
        .{ .send = .{ .dst = 3, .base = 1, .message = Symbols.wellKnown(.call), .argc = 1 } },
        .{ .define_global = .{ .name = sym_result, .src = 3 } },
        .{ .ret = 3 },
    };
    const fn_artifact: bytecode.Compiler.Artifact = .{
        .code = &call_code,
        .constants = &.{.{ .number = 42.0 }},
        .functions = &.{.{
            .name = sym_result,
            .arity = 1,
            .upvalues = &.{},
            .code = &fn_code,
        }},
    };
    {
        var rc = gc_mod.Refcount.init(testing.allocator);
        defer rc.deinit();
        {
            var env = try Environment.init(testing.allocator, rc.gc(), .{});
            defer env.deinit();
            var vm = Machine.init(testing.allocator, &env, .{});
            defer vm.deinit();
            var trace = try Trace.init(testing.allocator, rc.gc(), &fn_artifact, .{});
            defer trace.deinit();

            const fnDeopt = struct {
                fn run(ctx: *Trace.JitExecCtx) callconv(.c) u32 {
                    ctx.regs[1] = object.RawValue.fromValue(.{ .number = -1.0 });
                    ctx.resume_pc = 0;
                    ctx.exit_reason = .deopt_guard;
                    return @backingInt(Trace.ExitReason.deopt_guard);
                }
            }.run;
            trace.functionProfile(1).jit_block = .{
                .entry = fnDeopt,
                .meta = .{ .func_id = 1, .start_pc = 0, .end_pc = 2, .live_in_mask = 0b10, .live_out_mask = 0b10 },
            };
            try vm.runWithTrace(&fn_artifact, &symbols, &trace);
            try testing.expectEqual(@as(f64, 42.0), env.getGlobal(env.lookupSymbol("result").?).?.number);

            trace.functionProfile(1).jit_block = .{
                .entry = errDivZeroStub,
                .meta = .{ .func_id = 1, .start_pc = 0, .end_pc = 2, .live_in_mask = 0b10, .live_out_mask = 0b100 },
            };
            try testing.expectError(Machine.Error.DivisionByZero, vm.runWithTrace(&fn_artifact, &symbols, &trace));
        }
        try testing.expectEqual(@as(usize, 0), rc.live_objects);
    }
}
