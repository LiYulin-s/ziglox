const std = @import("std");
const Io = std.Io;
const ziglox = @import("ziglox");

const usage =
    \\Usage: ziglox [options] <script.lox>
    \\
    \\Options:
    \\  --gc=refcount|tracing  Garbage collector backend (default: refcount)
    \\  --threshold=<bytes>    Initial tracing GC threshold (default: 65536)
    \\  --no-trace             Disable selector-trace fast paths
    \\  -h, --help             Print this help
    \\
;

const GcBackend = enum { refcount, tracing };

pub fn main(init: std.process.Init) !void {
    const code = try run(init);
    if (code != 0) std.process.exit(code);
}

fn run(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var script_path: ?[]const u8 = null;
    var backend: GcBackend = .refcount;
    var threshold: usize = 64 * 1024;
    var enable_trace = true;

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try writeStdout(io, usage);
            return 0;
        } else if (std.mem.eql(u8, arg, "--no-trace")) {
            enable_trace = false;
        } else if (std.mem.startsWith(u8, arg, "--gc=")) {
            const value = arg["--gc=".len..];
            if (std.mem.eql(u8, value, "refcount")) {
                backend = .refcount;
            } else if (std.mem.eql(u8, value, "tracing")) {
                backend = .tracing;
            } else {
                std.debug.print("ziglox: unknown GC backend '{s}'\n", .{value});
                return 2;
            }
        } else if (std.mem.startsWith(u8, arg, "--threshold=")) {
            threshold = std.fmt.parseInt(usize, arg["--threshold=".len..], 10) catch {
                std.debug.print("ziglox: invalid threshold '{s}'\n", .{arg["--threshold=".len..]});
                return 2;
            };
        } else if (std.mem.startsWith(u8, arg, "-")) {
            std.debug.print("ziglox: unknown option '{s}'\n", .{arg});
            return 2;
        } else if (script_path == null) {
            script_path = arg;
        } else {
            std.debug.print("ziglox: unexpected argument '{s}'\n", .{arg});
            return 2;
        }
    }

    const path = script_path orelse {
        try writeStdout(io, usage);
        return 2;
    };

    const source = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 * 1024 * 1024)) catch |err| {
        std.debug.print("ziglox: cannot read '{s}': {s}\n", .{ path, @errorName(err) });
        return 1;
    };
    defer gpa.free(source);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    var tokenizer: ziglox.parse.Tokenizer = .init(source);
    const tokens = tokenizer.tokenize(arena_alloc) catch |err| {
        printDiagnostic(path, tokenizer.diagnostic, @errorName(err));
        return 1;
    };

    var symbols = try ziglox.Symbols.init(arena_alloc);
    defer symbols.deinit(arena_alloc);

    var parser: ziglox.parse.Parser = .init(arena_alloc, tokens, &symbols);
    const statements = parser.parse() catch |err| {
        printDiagnostic(path, parser.diagnostic, @errorName(err));
        return 1;
    };

    const artifact = ziglox.bytecode.Compiler.compile(arena_alloc, statements, &symbols) catch |err| {
        std.debug.print("{s}: compile error: {s}\n", .{ path, @errorName(err) });
        return 1;
    };

    var refcount: ziglox.gc.Refcount = undefined;
    var tracing: ziglox.gc.Tracing = undefined;
    const gc = switch (backend) {
        .refcount => blk: {
            refcount = .init(gpa);
            break :blk refcount.gc();
        },
        .tracing => blk: {
            tracing = .init(gpa, .{ .initial_threshold = threshold });
            break :blk tracing.gc();
        },
    };
    defer {
        switch (backend) {
            .refcount => refcount.deinit(),
            .tracing => tracing.deinit(),
        }
    }

    var output = ziglox.vm.Output.Buffer.init(gpa);
    defer output.deinit();

    const fs_loader: ziglox.vm.Loader.Filesystem = .{ .io = io };
    var env = try ziglox.vm.Environment.init(gpa, gc, .{
        .output = output.output(),
        .loader = fs_loader.loader(),
    });
    defer env.deinit();

    var machine = ziglox.vm.Machine.init(gpa, &env, .{
        .enable_trace = enable_trace,
    });
    defer machine.deinit();

    machine.runArtifact(&artifact, &symbols, path) catch |err| {
        try writeStdout(io, output.slice());
        if (err == error.ImportError or err == error.EvalError) {
            if (env.last_diagnostic) |detail| {
                const kind = if (err == error.ImportError) "import" else "eval";
                std.debug.print("ziglox: {s} error: {s}\n", .{ kind, detail });
                return 1;
            }
        }
        std.debug.print("ziglox: runtime error: {s}\n", .{@errorName(err)});
        return 1;
    };

    try writeStdout(io, output.slice());
    return 0;
}

fn writeStdout(io: Io, bytes: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var file_writer: Io.File.Writer = .init(.stdout(), io, &buffer);
    try file_writer.interface.writeAll(bytes);
    try file_writer.interface.flush();
}

fn printDiagnostic(path: []const u8, diagnostic: ?ziglox.parse.Diagnostic, fallback: []const u8) void {
    const diag = diagnostic orelse {
        std.debug.print("{s}: error: {s}\n", .{ path, fallback });
        return;
    };

    std.debug.print("{s}:{d}:{d}: error: ", .{
        path,
        diag.position.line,
        diag.position.column,
    });
    switch (diag.item) {
        .unexpected_character => |byte| std.debug.print("unexpected character '{c}'\n", .{byte}),
        .unterminated_string => std.debug.print("unterminated string\n", .{}),
        .unexpected_token => |unexpected| {
            std.debug.print("expected ", .{});
            for (unexpected.expected, 0..) |tag, i| {
                if (i != 0) std.debug.print(" or ", .{});
                std.debug.print("{s}", .{@tagName(tag)});
            }
            std.debug.print(", found {s} '{s}'\n", .{
                @tagName(unexpected.found.tag),
                unexpected.found.lexeme,
            });
        },
        .invalid_assignment_target => std.debug.print("invalid assignment target\n", .{}),
        .integer_overflow => |tok| std.debug.print("integer literal '{s}' overflows i64\n", .{tok.lexeme}),
    }
}
