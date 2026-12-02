//! Official Crafting Interpreters Lox test suite runner for `ziglox`.
//!
//! Walks `tests/lox/`, parses `// expect:`, `// expect runtime error:`, and
//! compile/parse `// ... Error` expectations, and executes every test under
//! both `gc.Refcount` and `gc.Tracing` backends with detailed `std.log` timing
//! and GC statistics.
//!
//! Optional CLI flags (via `zig build test-lox -- [flags]`):
//!   --verbose   Log timing and outcome for every individual test.
//!   --ext       Run only `tests/ext/*.lox` (ZigLox extension tests).
//!   --bench     Run `tests/lox/benchmark/*.lox` instead of the correctness suite.
//!   --pressure  Run `tests/pressure/*.lox` with expectation checks and timing comparison.
//!   --no-trace  Disable side-channel Trace / overload chains (for A/B speed comparison).

const std = @import("std");
const builtin = @import("builtin");
const ziglox = @import("ziglox");

pub const std_options: std.Options = .{
    .log_level = .debug,
};

const log = std.log.scoped(.lox_suite);

const tracing_threshold_bytes: usize = 4096;

const Outcome = enum { ok, compile_error, runtime_error };

const Expectation = struct {
    stdout: []u8,
    expect_compile_error: bool = false,
    expect_runtime_error: bool = false,
    is_nontest: bool = false,

    fn deinit(self: Expectation, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
    }
};

fn parseExpectations(gpa: std.mem.Allocator, source: []const u8) !Expectation {
    var stdout: std.ArrayList(u8) = .empty;
    errdefer stdout.deinit(gpa);

    var expect_compile_error = false;
    var expect_runtime_error = false;
    var is_nontest = false;

    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const comment_idx = std.mem.indexOf(u8, line, "//") orelse continue;
        var comment = std.mem.trim(u8, line[comment_idx + 2 ..], " \t");
        while (std.mem.startsWith(u8, comment, "//")) {
            comment = std.mem.trim(u8, comment[2..], " \t");
        }

        if (std.mem.eql(u8, comment, "nontest")) {
            is_nontest = true;
            continue;
        }
        if (std.mem.startsWith(u8, comment, "expect: ")) {
            try stdout.appendSlice(gpa, comment["expect: ".len..]);
            try stdout.append(gpa, '\n');
            continue;
        }
        if (std.mem.eql(u8, comment, "expect:")) {
            try stdout.append(gpa, '\n');
            continue;
        }
        if (std.mem.startsWith(u8, comment, "expect runtime error:")) {
            expect_runtime_error = true;
            continue;
        }
        if (std.mem.startsWith(u8, comment, "Error") or
            std.mem.indexOf(u8, comment, "] Error") != null)
        {
            expect_compile_error = true;
        }
    }

    return .{
        .stdout = try stdout.toOwnedSlice(gpa),
        .expect_compile_error = expect_compile_error,
        .expect_runtime_error = expect_runtime_error,
        .is_nontest = is_nontest,
    };
}

fn shouldSkipPath(rel_path: []const u8, bench_mode: bool) bool {
    if (!std.mem.endsWith(u8, rel_path, ".lox")) return true;
    if (bench_mode) {
        return !std.mem.startsWith(u8, rel_path, "benchmark/");
    }
    if (std.mem.startsWith(u8, rel_path, "benchmark/")) return true;
    if (std.mem.startsWith(u8, rel_path, "expressions/")) return true;
    if (std.mem.startsWith(u8, rel_path, "scanning/")) return true;
    if (std.mem.startsWith(u8, rel_path, "limit/") and
        !std.mem.eql(u8, rel_path, "limit/stack_overflow.lox"))
    {
        return true;
    }
    return false;
}

fn categoryOf(rel_path: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, rel_path, '/')) |idx| {
        return rel_path[0..idx];
    }
    return "(root)";
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn nsToUs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000.0;
}

fn elapsedNs(io: std.Io, start: std.Io.Timestamp) u64 {
    const end = std.Io.Clock.awake.now(io);
    const diff = start.durationTo(end).nanoseconds;
    return if (diff > 0) @intCast(diff) else 0;
}

const CompiledProgram = struct {
    arena: std.heap.ArenaAllocator,
    symbols: ziglox.Symbols,
    artifact: ziglox.bytecode.Compiler.Artifact,

    fn deinit(self: *CompiledProgram) void {
        self.arena.deinit();
    }
};

const CompileResult = union(enum) {
    ok: CompiledProgram,
    err: []const u8,
};

fn compileSource(gpa: std.mem.Allocator, source: []const u8) !CompileResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const arena_alloc = arena.allocator();

    var tokenizer: ziglox.parse.Tokenizer = .init(source);
    const tokens = tokenizer.tokenize(arena_alloc) catch |err| {
        arena.deinit();
        return .{ .err = @errorName(err) };
    };
    var symbols = try ziglox.Symbols.init(arena_alloc);
    var parser: ziglox.parse.Parser = .init(arena_alloc, tokens, &symbols);
    const stmts = parser.parse() catch |err| {
        arena.deinit();
        return .{ .err = @errorName(err) };
    };
    const artifact = ziglox.bytecode.Compiler.compile(arena_alloc, stmts, &symbols) catch |err| {
        arena.deinit();
        return .{ .err = @errorName(err) };
    };
    return .{ .ok = .{
        .arena = arena,
        .symbols = symbols,
        .artifact = artifact,
    } };
}

const ExecResult = struct {
    outcome: Outcome,
    err_name: ?[]const u8 = null,
    stdout: []u8,
    exec_ns: u64,
    trace_summary: ziglox.vm.Trace.Summary = .{},
};

fn executeProgram(
    io: std.Io,
    gpa: std.mem.Allocator,
    gc: ziglox.Gc,
    prog: *const CompiledProgram,
    origin_path: ?[]const u8,
    max_frames: usize,
    enable_trace: bool,
) !ExecResult {
    var out_buf = ziglox.vm.Output.Buffer.init(gpa);
    errdefer out_buf.deinit();

    const fs_loader: ziglox.vm.Loader.Filesystem = .{ .io = io };

    const t0 = std.Io.Clock.awake.now(io);
    var env = try ziglox.vm.Environment.init(gpa, gc, .{
        .output = out_buf.output(),
        .loader = fs_loader.loader(),
    });
    defer env.deinit();

    var vm = ziglox.vm.Machine.init(gpa, &env, .{
        .max_frames = max_frames,
        .enable_trace = enable_trace,
    });
    defer vm.deinit();

    var trace_opt: ?ziglox.vm.Trace = if (enable_trace)
        try ziglox.vm.Trace.init(gpa, gc, &prog.artifact, .{})
    else
        null;
    defer if (trace_opt) |*t| t.deinit();

    const trace_ptr: ?*ziglox.vm.Trace = if (trace_opt) |*t| t else null;
    vm.runArtifactWithTrace(&prog.artifact, &prog.symbols, origin_path, trace_ptr) catch |err| {
        const dt = elapsedNs(io, t0);
        return .{
            .outcome = .runtime_error,
            .err_name = @errorName(err),
            .stdout = try out_buf.bytes.toOwnedSlice(gpa),
            .exec_ns = dt,
            .trace_summary = if (trace_opt) |*t| t.summary() else .{},
        };
    };
    const dt = elapsedNs(io, t0);

    return .{
        .outcome = .ok,
        .stdout = try out_buf.bytes.toOwnedSlice(gpa),
        .exec_ns = dt,
        .trace_summary = if (trace_opt) |*t| t.summary() else .{},
    };
}

fn verifyResult(
    gpa: std.mem.Allocator,
    backend_name: []const u8,
    rel_path: []const u8,
    exp: Expectation,
    outcome: Outcome,
    err_name: ?[]const u8,
    stdout: []const u8,
    failures: *std.ArrayList([]u8),
) !bool {
    if (exp.expect_compile_error) {
        if (outcome != .compile_error) {
            try failures.append(gpa, try std.fmt.allocPrint(
                gpa,
                "[{s}] {s}: expected compile error, got {s} ({s})",
                .{ backend_name, rel_path, @tagName(outcome), err_name orelse "none" },
            ));
            return false;
        }
        return true;
    }

    if (exp.expect_runtime_error) {
        if (outcome != .runtime_error) {
            try failures.append(gpa, try std.fmt.allocPrint(
                gpa,
                "[{s}] {s}: expected runtime error, got {s} ({s})",
                .{ backend_name, rel_path, @tagName(outcome), err_name orelse "none" },
            ));
            return false;
        }
        if (!std.mem.eql(u8, stdout, exp.stdout)) {
            try failures.append(gpa, try std.fmt.allocPrint(
                gpa,
                "[{s}] {s}: stdout before runtime error mismatch\n  expected: {f}\n  actual:   {f}",
                .{ backend_name, rel_path, std.zig.fmtString(exp.stdout), std.zig.fmtString(stdout) },
            ));
            return false;
        }
        return true;
    }

    if (outcome != .ok) {
        try failures.append(gpa, try std.fmt.allocPrint(
            gpa,
            "[{s}] {s}: unexpected {s} ({s})",
            .{ backend_name, rel_path, @tagName(outcome), err_name orelse "none" },
        ));
        return false;
    }

    if (!std.mem.eql(u8, stdout, exp.stdout)) {
        try failures.append(gpa, try std.fmt.allocPrint(
            gpa,
            "[{s}] {s}: stdout mismatch\n  expected: {f}\n  actual:   {f}",
            .{ backend_name, rel_path, std.zig.fmtString(exp.stdout), std.zig.fmtString(stdout) },
        ));
        return false;
    }

    return true;
}

const CategoryStats = struct {
    name: []const u8,
    total: usize = 0,
    passed_rc: usize = 0,
    passed_tr: usize = 0,
    compile_ns: u64 = 0,
    rc_ns: u64 = 0,
    tr_ns: u64 = 0,
    tr_collections: usize = 0,
};

const TestTiming = struct {
    path: []const u8,
    compile_ns: u64,
    rc_ns: u64,
    tr_ns: u64,
    tr_collections: usize,

    fn totalVmNs(self: TestTiming) u64 {
        return self.rc_ns + self.tr_ns;
    }
};

fn runBenchmarks(io: std.Io, gpa: std.mem.Allocator, dir: std.Io.Dir, paths: []const []u8, enable_trace: bool) !void {
    log.info("=== Lox Benchmarks ({d} files, optimize={s}, trace={}) ===", .{
        paths.len, @tagName(builtin.mode), enable_trace,
    });
    log.info("{s:<28} {s:>10} {s:>12} {s:>12} {s:>8}", .{
        "benchmark", "compile", "refcount", "tracing", "gc_runs",
    });

    for (paths) |rel_path| {
        const source = try dir.readFileAlloc(io, rel_path, gpa, .limited(1024 * 1024));
        defer gpa.free(source);

        const tc0 = std.Io.Clock.awake.now(io);
        var compiled = try compileSource(gpa, source);
        const compile_ns = elapsedNs(io, tc0);

        switch (compiled) {
            .err => |e| {
                log.err("{s}: compile error ({s})", .{ rel_path, e });
                continue;
            },
            .ok => |*prog| {
                defer prog.deinit();
                const full_path = try std.Io.Dir.path.join(gpa, &.{ "tests/lox", rel_path });
                defer gpa.free(full_path);

                var rc = ziglox.gc.Refcount.init(gpa);
                defer rc.deinit();
                const rc_res = try executeProgram(io, gpa, rc.gc(), prog, full_path, 256, enable_trace);
                defer gpa.free(rc_res.stdout);

                var tr = ziglox.gc.Tracing.init(gpa, .{ .initial_threshold = 64 * 1024, .growth_factor = 2 });
                defer tr.deinit();
                const tr_res = try executeProgram(io, gpa, tr.gc(), prog, full_path, 256, enable_trace);
                defer gpa.free(tr_res.stdout);

                log.info("{s:<28} {d:>8.2}ms {d:>10.2}ms {d:>10.2}ms {d:>8}", .{
                    rel_path,
                    nsToMs(compile_ns),
                    nsToMs(rc_res.exec_ns),
                    nsToMs(tr_res.exec_ns),
                    tr.collections,
                });
            },
        }
    }
}

fn runPressureSuite(io: std.Io, gpa: std.mem.Allocator, enable_trace: bool) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, "tests/pressure", .{ .iterate = true });
    defer dir.close(io);

    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |p| gpa.free(p);
        paths.deinit(gpa);
    }

    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".lox")) continue;
        try paths.append(gpa, try gpa.dupe(u8, entry.path));
    }

    std.mem.sort([]u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    var failures: std.ArrayList([]u8) = .empty;
    defer {
        for (failures.items) |f| gpa.free(f);
        failures.deinit(gpa);
    }

    const pressure_threshold: usize = 64 * 1024;
    log.info("=== Pressure Suite ({d} workloads, optimize={s}, trace={}, tracing_threshold={d}B) ===", .{
        paths.items.len, @tagName(builtin.mode), enable_trace, pressure_threshold,
    });
    log.info("{s:<22} {s:>10} {s:>10} {s:>6} {s:>6}  {s}", .{
        "workload", "refcount", "tracing", "gc", "rc/tr", "pic (mono/poly/mega, hit%)",
    });

    var total_compile_ns: u64 = 0;
    var total_rc_ns: u64 = 0;
    var total_tr_ns: u64 = 0;
    var total_gc: usize = 0;
    var passed: usize = 0;

    for (paths.items) |rel_path| {
        const source = try dir.readFileAlloc(io, rel_path, gpa, .limited(1024 * 1024));
        defer gpa.free(source);

        const exp = try parseExpectations(gpa, source);
        defer exp.deinit(gpa);

        const tc0 = std.Io.Clock.awake.now(io);
        var compiled = try compileSource(gpa, source);
        const compile_ns = elapsedNs(io, tc0);
        total_compile_ns += compile_ns;

        switch (compiled) {
            .err => |e| {
                try failures.append(gpa, try std.fmt.allocPrint(gpa, "{s}: compile error ({s})", .{ rel_path, e }));
            },
            .ok => |*prog| {
                defer prog.deinit();
                const full_path = try std.Io.Dir.path.join(gpa, &.{ "tests/pressure", rel_path });
                defer gpa.free(full_path);

                var rc = ziglox.gc.Refcount.init(gpa);
                defer rc.deinit();
                const rc_res = try executeProgram(io, gpa, rc.gc(), prog, full_path, 256, enable_trace);
                defer gpa.free(rc_res.stdout);
                const rc_ok = try verifyResult(gpa, "refcount", rel_path, exp, rc_res.outcome, rc_res.err_name, rc_res.stdout, &failures);

                var tr = ziglox.gc.Tracing.init(gpa, .{
                    .initial_threshold = pressure_threshold,
                    .growth_factor = 2,
                });
                defer tr.deinit();
                const tr_res = try executeProgram(io, gpa, tr.gc(), prog, full_path, 256, enable_trace);
                defer gpa.free(tr_res.stdout);
                const tr_ok = try verifyResult(gpa, "tracing", rel_path, exp, tr_res.outcome, tr_res.err_name, tr_res.stdout, &failures);

                if (rc_ok and tr_ok) passed += 1;
                total_rc_ns += rc_res.exec_ns;
                total_tr_ns += tr_res.exec_ns;
                total_gc += tr.collections;

                const ratio = if (tr_res.exec_ns > 0)
                    @as(f64, @floatFromInt(rc_res.exec_ns)) / @as(f64, @floatFromInt(tr_res.exec_ns))
                else
                    0;

                const s = tr_res.trace_summary;
                log.info("{s:<22} {d:>8.2}ms {d:>8.2}ms {d:>6} {d:>5.2}x  {d}/{d}/{d} ({d:.1}%, calls={d}, loops={d})", .{
                    rel_path,
                    nsToMs(rc_res.exec_ns),
                    nsToMs(tr_res.exec_ns),
                    tr.collections,
                    ratio,
                    s.monomorphic_sites,
                    s.polymorphic_sites,
                    s.megamorphic_sites,
                    s.fastHitRate(),
                    s.total_calls,
                    s.total_backedges,
                });
            },
        }
    }

    const total_ratio = if (total_tr_ns > 0)
        @as(f64, @floatFromInt(total_rc_ns)) / @as(f64, @floatFromInt(total_tr_ns))
    else
        0;

    log.info("=== Pressure Summary (trace={}) ===", .{enable_trace});
    log.info("passed: {d}/{d} | compile={d:.2}ms | refcount={d:.2}ms | tracing={d:.2}ms (gc_runs={d}) | rc/tr={d:.2}x", .{
        passed,
        paths.items.len,
        nsToMs(total_compile_ns),
        nsToMs(total_rc_ns),
        nsToMs(total_tr_ns),
        total_gc,
        total_ratio,
    });

    if (failures.items.len > 0) {
        log.err("pressure failures ({d}):", .{failures.items.len});
        for (failures.items) |msg| log.err("  {s}", .{msg});
        std.process.exit(1);
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var verbose = false;
    var ext_only = false;
    var bench_mode = false;
    var pressure_mode = false;
    var enable_trace = true;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) verbose = true;
        if (std.mem.eql(u8, arg, "--ext")) ext_only = true;
        if (std.mem.eql(u8, arg, "--bench")) bench_mode = true;
        if (std.mem.eql(u8, arg, "--pressure")) pressure_mode = true;
        if (std.mem.eql(u8, arg, "--no-trace")) enable_trace = false;
    }

    if (pressure_mode) {
        try runPressureSuite(io, gpa, enable_trace);
        return;
    }

    if (bench_mode) {
        var dir = try std.Io.Dir.cwd().openDir(io, "tests/lox", .{ .iterate = true });
        defer dir.close(io);

        var paths: std.ArrayList([]u8) = .empty;
        defer {
            for (paths.items) |p| gpa.free(p);
            paths.deinit(gpa);
        }

        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (shouldSkipPath(entry.path, true)) continue;
            try paths.append(gpa, try gpa.dupe(u8, entry.path));
        }

        std.mem.sort([]u8, paths.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        try runBenchmarks(io, gpa, dir, paths.items, enable_trace);
        return;
    }

    var all_ok = true;
    if (!ext_only) {
        if (!try runCorrectnessSuite(io, gpa, "tests/lox", "Lox official testsuite", true, verbose, enable_trace)) {
            all_ok = false;
        }
    }
    if (!try runCorrectnessSuite(io, gpa, "tests/ext", "ZigLox extension suite", false, verbose, enable_trace)) {
        all_ok = false;
    }
    if (!all_ok) std.process.exit(1);
}

fn runCorrectnessSuite(
    io: std.Io,
    gpa: std.mem.Allocator,
    root_dir: []const u8,
    label: []const u8,
    filter_official: bool,
    verbose: bool,
    enable_trace: bool,
) !bool {
    var dir = try std.Io.Dir.cwd().openDir(io, root_dir, .{ .iterate = true });
    defer dir.close(io);

    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |p| gpa.free(p);
        paths.deinit(gpa);
    }

    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (filter_official) {
            if (shouldSkipPath(entry.path, false)) continue;
        } else {
            if (!std.mem.endsWith(u8, entry.path, ".lox")) continue;
        }
        try paths.append(gpa, try gpa.dupe(u8, entry.path));
    }

    std.mem.sort([]u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    const suite_start = std.Io.Clock.awake.now(io);
    log.info("starting {s} ({d} candidate files, optimize={s}, trace={}, tracing_threshold={d}B)", .{
        label, paths.items.len, @tagName(builtin.mode), enable_trace, tracing_threshold_bytes,
    });

    var failures: std.ArrayList([]u8) = .empty;
    defer {
        for (failures.items) |f| gpa.free(f);
        failures.deinit(gpa);
    }

    var categories: std.ArrayList(CategoryStats) = .empty;
    defer categories.deinit(gpa);

    var timings: std.ArrayList(TestTiming) = .empty;
    defer timings.deinit(gpa);

    var total: usize = 0;
    var passed_rc: usize = 0;
    var passed_tr: usize = 0;
    var skipped: usize = 0;
    var total_compile_ns: u64 = 0;
    var total_rc_ns: u64 = 0;
    var total_tr_ns: u64 = 0;
    var total_tr_collections: usize = 0;
    var executed_count: usize = 0;

    for (paths.items) |rel_path| {
        const source = try dir.readFileAlloc(io, rel_path, gpa, .limited(1024 * 1024));
        defer gpa.free(source);

        const exp = try parseExpectations(gpa, source);
        defer exp.deinit(gpa);
        if (exp.is_nontest) {
            skipped += 1;
            continue;
        }
        total += 1;

        const cat_name = categoryOf(rel_path);
        const cat = blk: {
            if (categories.items.len > 0 and std.mem.eql(u8, categories.items[categories.items.len - 1].name, cat_name)) {
                break :blk &categories.items[categories.items.len - 1];
            }
            try categories.append(gpa, .{ .name = cat_name });
            break :blk &categories.items[categories.items.len - 1];
        };
        cat.total += 1;

        const tc0 = std.Io.Clock.awake.now(io);
        var compiled = try compileSource(gpa, source);
        const compile_ns = elapsedNs(io, tc0);
        total_compile_ns += compile_ns;
        cat.compile_ns += compile_ns;

        var rc_ns: u64 = 0;
        var tr_ns: u64 = 0;
        var tr_cols: usize = 0;
        var rc_ok = false;
        var tr_ok = false;

        switch (compiled) {
            .err => |err_name| {
                rc_ok = try verifyResult(gpa, "refcount", rel_path, exp, .compile_error, err_name, "", &failures);
                tr_ok = try verifyResult(gpa, "tracing", rel_path, exp, .compile_error, err_name, "", &failures);
            },
            .ok => |*prog| {
                defer prog.deinit();
                executed_count += 1;
                const full_path = try std.Io.Dir.path.join(gpa, &.{ root_dir, rel_path });
                defer gpa.free(full_path);

                {
                    var rc = ziglox.gc.Refcount.init(gpa);
                    defer rc.deinit();
                    const res = try executeProgram(io, gpa, rc.gc(), prog, full_path, 64, enable_trace);
                    defer gpa.free(res.stdout);
                    rc_ns = res.exec_ns;
                    rc_ok = try verifyResult(gpa, "refcount", rel_path, exp, res.outcome, res.err_name, res.stdout, &failures);
                }
                {
                    var tr = ziglox.gc.Tracing.init(gpa, .{
                        .initial_threshold = tracing_threshold_bytes,
                        .growth_factor = 2,
                    });
                    defer tr.deinit();
                    const res = try executeProgram(io, gpa, tr.gc(), prog, full_path, 64, enable_trace);
                    defer gpa.free(res.stdout);
                    tr_ns = res.exec_ns;
                    tr_cols = tr.collections;
                    tr_ok = try verifyResult(gpa, "tracing", rel_path, exp, res.outcome, res.err_name, res.stdout, &failures);
                }
            },
        }

        if (rc_ok) {
            passed_rc += 1;
            cat.passed_rc += 1;
        }
        if (tr_ok) {
            passed_tr += 1;
            cat.passed_tr += 1;
        }
        total_rc_ns += rc_ns;
        total_tr_ns += tr_ns;
        total_tr_collections += tr_cols;
        cat.rc_ns += rc_ns;
        cat.tr_ns += tr_ns;
        cat.tr_collections += tr_cols;

        try timings.append(gpa, .{
            .path = rel_path,
            .compile_ns = compile_ns,
            .rc_ns = rc_ns,
            .tr_ns = tr_ns,
            .tr_collections = tr_cols,
        });

        if (verbose) {
            log.debug("{s:<42} compile={d:>6.1}us rc={d:>7.1}us tr={d:>7.1}us gc={d}", .{
                rel_path,
                nsToUs(compile_ns),
                nsToUs(rc_ns),
                nsToUs(tr_ns),
                tr_cols,
            });
        }
    }

    const wall_ns = elapsedNs(io, suite_start);

    log.info("--- Category Breakdown ---", .{});
    log.info("{s:<18} {s:>7} {s:>10} {s:>10} {s:>10} {s:>6}", .{
        "category", "pass", "compile", "refcount", "tracing", "gc",
    });
    for (categories.items) |c| {
        log.info("{s:<18} {d:>3}/{d:<3} {d:>8.2}ms {d:>8.2}ms {d:>8.2}ms {d:>6}", .{
            c.name,
            @min(c.passed_rc, c.passed_tr),
            c.total,
            nsToMs(c.compile_ns),
            nsToMs(c.rc_ns),
            nsToMs(c.tr_ns),
            c.tr_collections,
        });
    }

    std.mem.sort(TestTiming, timings.items, {}, struct {
        fn greaterThan(_: void, a: TestTiming, b: TestTiming) bool {
            return a.totalVmNs() > b.totalVmNs();
        }
    }.greaterThan);

    log.info("--- Slowest 5 Tests (VM time) ---", .{});
    const top_n = @min(5, timings.items.len);
    for (timings.items[0..top_n]) |t| {
        log.info("  {s:<40} compile={d:>6.1}us  rc={d:>7.1}us  tr={d:>7.1}us  gc={d}", .{
            t.path,
            nsToUs(t.compile_ns),
            nsToUs(t.rc_ns),
            nsToUs(t.tr_ns),
            t.tr_collections,
        });
    }

    const avg_compile_us = if (total > 0) nsToUs(total_compile_ns) / @as(f64, @floatFromInt(total)) else 0;
    const avg_rc_us = if (executed_count > 0) nsToUs(total_rc_ns) / @as(f64, @floatFromInt(executed_count)) else 0;
    const avg_tr_us = if (executed_count > 0) nsToUs(total_tr_ns) / @as(f64, @floatFromInt(executed_count)) else 0;
    const ratio = if (total_tr_ns > 0) @as(f64, @floatFromInt(total_rc_ns)) / @as(f64, @floatFromInt(total_tr_ns)) else 0;

    log.info("=== Summary ===", .{});
    log.info("tests: {d} total ({d} executed, {d} compile-error, {d} skipped) | wall={d:.2}ms", .{
        total, executed_count, total - executed_count, skipped, nsToMs(wall_ns),
    });
    log.info("compile:  total={d:.2}ms  avg={d:.1}us/test", .{ nsToMs(total_compile_ns), avg_compile_us });
    log.info("refcount: {d}/{d} passed  total={d:.2}ms  avg={d:.1}us/exec", .{
        passed_rc, total, nsToMs(total_rc_ns), avg_rc_us,
    });
    log.info("tracing:  {d}/{d} passed  total={d:.2}ms  avg={d:.1}us/exec  gc_cycles={d}", .{
        passed_tr, total, nsToMs(total_tr_ns), avg_tr_us, total_tr_collections,
    });
    log.info("ratio (refcount / tracing): {d:.2}x", .{ratio});

    if (failures.items.len > 0) {
        log.err("failures ({d}):", .{failures.items.len});
        for (failures.items) |msg| {
            log.err("  {s}", .{msg});
        }
        return false;
    }
    return true;
}
