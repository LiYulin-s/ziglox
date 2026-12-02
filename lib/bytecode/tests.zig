//! Unit tests for `bytecode.Compiler`.

const std = @import("std");
const parse = @import("../parse.zig");
const Symbols = @import("../Symbols.zig");
const bytecode = @import("bytecode.zig");
const Compiler = @import("Compiler.zig");

const Symbol = bytecode.Symbol;
const Bytecode = bytecode.Bytecode;
const testing = std.testing;

fn compileTest(arena_alloc: std.mem.Allocator, symbols: *Symbols, source: []const u8) !Compiler.Artifact {
    var tokenizer: parse.Tokenizer = .init(source);
    const tokens = try tokenizer.tokenize(arena_alloc);
    var parser: parse.Parser = .init(arena_alloc, tokens, symbols);
    return Compiler.compile(arena_alloc, try parser.parse(), symbols);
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
    try expectSend(artifact.code, 4, Symbols.op(.multiply), 1);
    try expectSend(artifact.code, 5, Symbols.op(.add), 1);
    try testing.expectEqual(@as(usize, Symbols.reserved_count), symbols.count());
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
    const sym_y = symbols.lookup("y").?;
    var saw_set_local = false;
    var touched_y_as_global = false;
    for (artifact.code) |op| switch (op) {
        .move => |m| saw_set_local = saw_set_local or (m.dst == 1 and m.src == 2),
        .get_global => |g| touched_y_as_global = touched_y_as_global or (g.name == sym_y),
        .define_global => |g| touched_y_as_global = touched_y_as_global or (g.name == sym_y),
        .set_global => |g| touched_y_as_global = touched_y_as_global or (g.name == sym_y),
        else => {},
    };
    try testing.expect(saw_set_local);
    // The block's y stayed a pure register local and emitted zero global ops.
    try testing.expect(!touched_y_as_global);
}

test "function compiles to a closure and its own frame" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var symbols = try Symbols.init(arena.allocator());
    defer symbols.deinit(arena.allocator());

    const artifact = try compileTest(arena.allocator(), &symbols, "fun add(a, b) { return a + b; } add(1, 2);");
    try testing.expectEqual(@as(usize, 1), artifact.functions.len);
    const fun = artifact.functions[0];
    try testing.expectEqual(symbols.lookup("add").?, fun.name);
    try testing.expectEqual(@as(u32, 2), fun.arity);
    try testing.expectEqual(@as(usize, 0), fun.upvalues.len);
    // make_closure; define_global; load_global_object; load 1; load 2; send "add"
    try expectSend(artifact.code, 5, symbols.lookup("add").?, 2);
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

test "logical ops short-circuit, print sends directly to the global object" {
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
            (s.message == Symbols.wellKnown(.print) and s.argc == 1),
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
