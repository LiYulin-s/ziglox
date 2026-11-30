//! Public interface to the `ziglox` register VM and end-to-end Lox tests.

pub const Machine = @import("vm/Machine.zig");
pub const Frame = @import("vm/Frame.zig");
pub const Trace = @import("vm/Trace.zig");
pub const object = @import("vm/object.zig");
pub const Slot = object.Slot;

const std = @import("std");
const parse = @import("parse.zig");
const bytecode = @import("bytecode.zig");
const Symbols = @import("Symbols.zig");
const Gc = @import("value/Gc.zig");
const gc_mod = @import("gc.zig");

const testing = std.testing;

/// Compiles and runs a Lox `source` string on `gc`, returning the captured stdout
/// owned by `gpa`.
pub fn evalToOutput(
    gpa: std.mem.Allocator,
    gc: Gc,
    source: []const u8,
    options: Machine.Options,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    var tokenizer: parse.Tokenizer = .init(source);
    const tokens = try tokenizer.tokenize(arena_alloc);
    var parser: parse.Parser = .init(arena_alloc, tokens);
    const stmts = try parser.parse();

    var symbols = try Symbols.init(arena_alloc);
    defer symbols.deinit(arena_alloc);
    const artifact = try bytecode.Compiler.compile(arena_alloc, stmts, &symbols);

    var buf = Machine.Output.Buffer.init(gpa);
    errdefer buf.deinit();

    var opts = options;
    opts.output = buf.output();
    var vm = try Machine.init(gpa, gc, opts);
    defer vm.deinit();

    _ = try vm.run(&artifact, &symbols);
    return buf.bytes.toOwnedSlice(gpa);
}

fn expectLoxOutput(source: []const u8, expected: []const u8) !void {
    // 1. Run under Refcount GC.
    {
        var rc = gc_mod.Refcount.init(testing.allocator);
        defer rc.deinit();
        const out = try evalToOutput(testing.allocator, rc.gc(), source, .{});
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(expected, out);
    }
    // 2. Run under Tracing GC (low threshold to actively exercise safepoint collections).
    {
        var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512, .growth_factor = 2 });
        defer tr.deinit();
        const out = try evalToOutput(testing.allocator, tr.gc(), source, .{});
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
        try testing.expectError(expected_err, evalToOutput(testing.allocator, rc.gc(), source, .{}));
    }
    {
        var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 512 });
        defer tr.deinit();
        try testing.expectError(expected_err, evalToOutput(testing.allocator, tr.gc(), source, .{}));
        try tr.gc().collect();
        try testing.expectEqual(@as(usize, 0), tr.live_objects);
    }
}

test "lox: arithmetic, unary operators, strings, and equality" {
    try expectLoxOutput(
        \\print 1 + 2 * 3 - 4 / 2;
        \\print -(10 - 3);
        \\print "zig" + "lox";
        \\print !nil;
        \\print !false;
        \\print !0;
        \\print !"";
        \\print 1 == 1;
        \\print 1 != 2;
        \\print "ab" == "a" + "b";
        \\print nil == false;
        \\print 1 < 2;
        \\print 2 <= 2;
        \\print 3 > 4;
        \\print 4 >= 4;
    ,
        \\5
        \\-7
        \\ziglox
        \\true
        \\true
        \\false
        \\false
        \\true
        \\true
        \\true
        \\false
        \\true
        \\true
        \\false
        \\true
        \\
    );
}

test "lox: control flow, short-circuit logic, and lexical shadowing" {
    try expectLoxOutput(
        \\var x = "global";
        \\{
        \\    var x = "outer";
        \\    {
        \\        var x = "inner";
        \\        print x;
        \\    }
        \\    print x;
        \\}
        \\print x;
        \\
        \\var hits = 0;
        \\fun bump(v) { hits = hits + 1; return v; }
        \\print false and bump(true);
        \\print true or bump(false);
        \\print hits;
        \\print nil or "fallback";
        \\print "ok" and 42;
        \\
        \\var sum = 0;
        \\for (var i = 1; i <= 5; i = i + 1) {
        \\    if (i == 3) {
        \\        sum = sum + 10;
        \\    } else {
        \\        sum = sum + i;
        \\    }
        \\}
        \\print sum;
    ,
        \\inner
        \\outer
        \\global
        \\false
        \\true
        \\0
        \\fallback
        \\42
        \\22
        \\
    );
}

test "lox: recursion, nested closures, and upvalue closing" {
    try expectLoxOutput(
        \\fun fib(n) {
        \\    if (n <= 1) return n;
        \\    return fib(n - 1) + fib(n - 2);
        \\}
        \\print fib(10);
        \\
        \\fun makeCounter(start) {
        \\    var count = start;
        \\    fun inc(step) {
        \\        count = count + step;
        \\        return count;
        \\    }
        \\    return inc;
        \\}
        \\var c1 = makeCounter(10);
        \\var c2 = makeCounter(100);
        \\print c1(1);
        \\print c1(2);
        \\print c2(5);
        \\print c1(3);
        \\
        \\// Local self-recursive closure inside a block.
        \\{
        \\    fun fact(n) {
        \\        if (n <= 1) return 1;
        \\        return n * fact(n - 1);
        \\    }
        \\    print fact(5);
        \\}
    ,
        \\55
        \\11
        \\13
        \\105
        \\16
        \\120
        \\
    );
}

test "lox: classes, init, this, fields shadowing methods, and bound methods" {
    try expectLoxOutput(
        \\class Point {
        \\    init(x, y) {
        \\        this.x = x;
        \\        this.y = y;
        \\        if (x < 0) return;
        \\        this.tag = "pos";
        \\    }
        \\    sum() {
        \\        return this.x + this.y;
        \\    }
        \\    shift(dx) {
        \\        this.x = this.x + dx;
        \\        return this.sum();
        \\    }
        \\}
        \\var p = Point(3, 4);
        \\print Point;
        \\print p;
        \\print p.sum();
        \\print p.tag;
        \\var f = p.shift;
        \\print f(10);
        \\print p.x;
        \\
        \\// Early empty return in init still returns `this`.
        \\var neg = Point(-1, 2);
        \\print neg.x;
        \\
        \\// Field shadows method of the same name.
        \\fun custom() { return "shadowed"; }
        \\p.sum = custom;
        \\print p.sum();
    ,
        \\Point
        \\Point instance
        \\7
        \\pos
        \\17
        \\13
        \\-1
        \\shadowed
        \\
    );
}

test "lox: inheritance and super method dispatch" {
    try expectLoxOutput(
        \\class A {
        \\    method() { return "A"; }
        \\}
        \\class B < A {
        \\    method() { return "B:" + super.method(); }
        \\    test() { return super.method(); }
        \\}
        \\class C < B {
        \\    method() { return "C:" + super.method(); }
        \\}
        \\var c = C();
        \\print c.method();
        \\print c.test();
    ,
        \\C:B:A
        \\A
        \\
    );
}

test "lox: Smalltalk-style System module messages and bound methods" {
    const mockClock = struct {
        fn now(_: ?*anyopaque) f64 {
            return 123.5;
        }
    }.now;

    const source =
        \\System.show("via module");
        \\var p = System.show;
        \\p("via bound");
        \\print System.clock();
        \\print clock();
    ;
    const expected =
        \\via module
        \\via bound
        \\123.5
        \\123.5
        \\
    ;

    var rc = gc_mod.Refcount.init(testing.allocator);
    defer rc.deinit();
    const rc_out = try evalToOutput(testing.allocator, rc.gc(), source, .{
        .clock = .{ .nowFn = mockClock },
    });
    defer testing.allocator.free(rc_out);
    try testing.expectEqualStrings(expected, rc_out);

    var tr = gc_mod.Tracing.init(testing.allocator, .{ .initial_threshold = 256 });
    defer tr.deinit();
    const tr_out = try evalToOutput(testing.allocator, tr.gc(), source, .{
        .clock = .{ .nowFn = mockClock },
    });
    defer testing.allocator.free(tr_out);
    try testing.expectEqualStrings(expected, tr_out);
}

test "lox: allocation stress triggers safepoint Tracing GC and stays leak-free" {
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
    const out = try evalToOutput(testing.allocator, tr.gc(), source, .{});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("item-x\n", out);
    try testing.expect(tr.collections > 0);
    try tr.gc().collect();
    try testing.expectEqual(@as(usize, 0), tr.live_objects);

    var rc = gc_mod.Refcount.init(testing.allocator);
    defer rc.deinit();
    const rc_out = try evalToOutput(testing.allocator, rc.gc(), source, .{});
    defer testing.allocator.free(rc_out);
    try testing.expectEqualStrings("item-x\n", rc_out);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
}

test "lox: runtime errors unwind cleanly without leaking under both collectors" {
    try expectLoxError("print missing;", Machine.Error.UndefinedVariable);
    try expectLoxError("missing = 1;", Machine.Error.UndefinedVariable);
    try expectLoxError("class A {} var a = A(); print a.nope;", Machine.Error.UndefinedProperty);
    try expectLoxError("print -\"abc\";", Machine.Error.InvalidOperand);
    try expectLoxError("print \"a\" + 1;", Machine.Error.InvalidOperand);
    try expectLoxError("print 1 + true;", Machine.Error.InvalidOperand);
    try expectLoxError("123();", Machine.Error.NotCallable);
    try expectLoxError("fun f(a, b) {} f(1);", Machine.Error.ArityMismatch);
    try expectLoxError("class A {} A(1);", Machine.Error.ArityMismatch);
    try expectLoxError("var x = 1; class B < x {}", Machine.Error.SuperclassMustBeClass);
    try expectLoxError("fun loop() { return loop(); } loop();", Machine.Error.StackOverflow);
}

test "trace: hook observes hot function and injects GC-free C-ABI JitBlock" {
    // `addOne(x)` returns `x + 1`. When it gets hot (after 4 calls), the hook
    // injects a GC-free C-ABI JitBlock that computes `R1 = R1 + 1` and jumps
    // straight to the function's trailing `ret 1` instruction!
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
    var parser: parse.Parser = .init(a, tokens);
    const stmts = try parser.parse();
    var symbols = try Symbols.init(a);
    defer symbols.deinit(a);
    const artifact = try bytecode.Compiler.compile(a, stmts, &symbols);

    // Find the `ret` PC inside `addOne` (artifact.functions[0]).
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
        ret_pc: u32,
        ret_reg: u32,
        injected: bool = false,
        jit_runs: usize = 0,

        var active_ret_pc: u32 = 0;
        var active_ret_reg: u32 = 0;
        var active_runs: usize = 0;

        fn jitAddOne(ctx: *Trace.JitExecCtx) callconv(.c) u32 {
            // Guard: R1 must be a number; otherwise deopt back to pc 0.
            if (ctx.regs[1].kind != .number) {
                ctx.resume_pc = 0;
                ctx.exit_reason = .deopt_guard;
                return @backingInt(Trace.ExitReason.deopt_guard);
            }
            active_runs += 1;
            const x = ctx.regs[1].data.number;
            ctx.regs[active_ret_reg] = object.RawSlot.fromSlot(.{ .number = x + 1.0 });
            ctx.resume_pc = active_ret_pc;
            ctx.exit_reason = .ok;
            return @backingInt(Trace.ExitReason.ok);
        }

        fn onEvent(ctx: ?*anyopaque, _: *Trace, event: Trace.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (event) {
                .func_hot => |prof| {
                    if (std.mem.eql(u8, prof.name, "addOne") and !self.injected) {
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
                                .live_in_mask = 0b10, // R1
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

    var out_buf = Machine.Output.Buffer.init(testing.allocator);
    defer out_buf.deinit();

    Injector.active_runs = 0;
    var injector: Injector = .{ .ret_pc = ret_pc, .ret_reg = ret_reg };

    var vm = try Machine.init(testing.allocator, tr.gc(), .{
        .output = out_buf.output(),
    });
    defer vm.deinit();

    var trace = try Trace.init(testing.allocator, tr.gc(), &artifact, .{
        .hot_threshold = 4,
        .hook = .{ .ctx = &injector, .onEventFn = Injector.onEvent },
    });
    defer trace.deinit();

    _ = try vm.runWithTrace(&artifact, &symbols, &trace);
    try testing.expectEqualStrings("55\n", out_buf.slice());
    try testing.expect(injector.injected);
    // Calls 1..3 interpreted, call 4 triggers injection and executes JIT, calls 5..10 execute JIT (7 runs).
    try testing.expectEqual(@as(usize, 7), Injector.active_runs);
}
