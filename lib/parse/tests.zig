//! Unit tests and AST assertion helpers for `parse.Parser`.

const std = @import("std");
const Symbols = @import("../Symbols.zig");
const ast = @import("ast.zig");
const Diagnostic = @import("Diagnostic.zig");
const Parser = @import("Parser.zig");
const Token = @import("token.zig").Token;
const Tokenizer = @import("Tokenizer.zig");

const Symbol = Symbols.Symbol;

const Parsed = struct {
    symbols: Symbols,
    stmts: []const ast.Stmt,

    fn str(self: *const Parsed, sym: Symbol) []const u8 {
        return self.symbols.spelling(sym);
    }
};

fn parseTest(arena: *std.heap.ArenaAllocator, source: []const u8) !Parsed {
    const allocator = arena.allocator();
    var tokenizer: Tokenizer = .init(source);
    const tokens = try tokenizer.tokenize(allocator);
    var symbols = try Symbols.init(allocator);
    var parser: Parser = .init(allocator, tokens, &symbols);
    const stmts = try parser.parse();
    return .{
        .symbols = symbols,
        .stmts = stmts,
    };
}

fn expectExpression(stmt: ast.Stmt) !*const ast.Expr {
    return switch (stmt) {
        .expression => |expr| expr,
        else => error.ExpectedExpressionStatement,
    };
}

fn expectVarDecl(stmt: ast.Stmt) !ast.VarDecl {
    return switch (stmt) {
        .var_decl => |decl| decl,
        else => error.ExpectedVarDeclaration,
    };
}

fn expectBlock(stmt: ast.Stmt) ![]const ast.Stmt {
    return switch (stmt) {
        .block => |statements| statements,
        else => error.ExpectedBlock,
    };
}

fn expectFunction(stmt: ast.Stmt) !ast.Function {
    return switch (stmt) {
        .function => |decl| decl,
        else => error.ExpectedFunctionDeclaration,
    };
}

fn expectClass(stmt: ast.Stmt) !ast.Class {
    return switch (stmt) {
        .class => |class| class,
        else => error.ExpectedClassDeclaration,
    };
}

fn expectIf(stmt: ast.Stmt) !ast.If {
    return switch (stmt) {
        .if_stmt => |if_stmt| if_stmt,
        else => error.ExpectedIfStatement,
    };
}

fn expectWhile(stmt: ast.Stmt) !ast.While {
    return switch (stmt) {
        .while_stmt => |while_stmt| while_stmt,
        else => error.ExpectedWhileStatement,
    };
}

fn expectPrint(stmt: ast.Stmt) !*const ast.Expr {
    const expr = try expectExpression(stmt);
    const call_info = try expectCall(expr);
    if ((try expectVariable(call_info.callee)) != Symbols.wellKnown(.print) or call_info.arguments.len != 1) {
        return error.ExpectedPrintStatement;
    }
    return call_info.arguments[0];
}

fn expectLiteral(expr: *const ast.Expr) !ast.Literal {
    return switch (expr.*) {
        .literal => |literal| literal,
        else => error.ExpectedLiteral,
    };
}

fn expectLiteralTag(expr: *const ast.Expr, tag: std.meta.Tag(ast.Literal)) !void {
    try std.testing.expectEqual(tag, std.meta.activeTag(try expectLiteral(expr)));
}

fn expectBoolean(expr: *const ast.Expr) !bool {
    return switch (try expectLiteral(expr)) {
        .boolean => |value| value,
        else => error.ExpectedBoolean,
    };
}

fn expectNumber(expr: *const ast.Expr) !f64 {
    return switch (try expectLiteral(expr)) {
        .number => |value| value,
        else => error.ExpectedNumber,
    };
}

fn expectInteger(expr: *const ast.Expr) !i64 {
    return switch (try expectLiteral(expr)) {
        .integer => |value| value,
        else => error.ExpectedInteger,
    };
}

fn expectString(expr: *const ast.Expr) ![]const u8 {
    return switch (try expectLiteral(expr)) {
        .string => |value| value,
        else => error.ExpectedString,
    };
}

fn expectVariable(expr: *const ast.Expr) !Symbol {
    return switch (expr.*) {
        .variable => |name| name,
        else => error.ExpectedVariable,
    };
}

fn expectSuper(expr: *const ast.Expr) !Symbol {
    return switch (expr.*) {
        .super => |name| name,
        else => error.ExpectedSuper,
    };
}

const UnaryInfo = struct {
    op: ast.UnaryOp,
    operand: *const ast.Expr,
};

fn expectUnary(expr: *const ast.Expr) !UnaryInfo {
    return switch (expr.*) {
        .unary => |node| .{ .op = node.op, .operand = node.operand },
        else => error.ExpectedUnary,
    };
}

const BinaryInfo = struct {
    left: *const ast.Expr,
    op: ast.BinaryOp,
    right: *const ast.Expr,
};

fn expectBinary(expr: *const ast.Expr) !BinaryInfo {
    return switch (expr.*) {
        .binary => |binary| .{
            .left = binary.left,
            .op = binary.op,
            .right = binary.right,
        },
        else => error.ExpectedBinary,
    };
}

const LogicalInfo = struct {
    left: *const ast.Expr,
    op: ast.LogicalOp,
    right: *const ast.Expr,
};

fn expectLogical(expr: *const ast.Expr) !LogicalInfo {
    return switch (expr.*) {
        .logical => |logical| .{
            .left = logical.left,
            .op = logical.op,
            .right = logical.right,
        },
        else => error.ExpectedLogical,
    };
}

const AssignInfo = struct {
    name: Symbol,
    value: *const ast.Expr,
};

fn expectAssign(expr: *const ast.Expr) !AssignInfo {
    return switch (expr.*) {
        .assign => |assign| .{ .name = assign.name, .value = assign.value },
        else => error.ExpectedAssignment,
    };
}

const CallInfo = struct {
    callee: *const ast.Expr,
    arguments: []const *const ExprPtr,
};
const ExprPtr = ast.Expr;

fn expectCall(expr: *const ast.Expr) !CallInfo {
    return switch (expr.*) {
        .call => |node| .{ .callee = node.callee, .arguments = node.arguments },
        else => error.ExpectedCall,
    };
}

const GetInfo = struct {
    object: *const ast.Expr,
    name: Symbol,
};

fn expectGet(expr: *const ast.Expr) !GetInfo {
    return switch (expr.*) {
        .get => |get| .{ .object = get.object, .name = get.name },
        else => error.ExpectedGet,
    };
}

const SetInfo = struct {
    object: *const ast.Expr,
    name: Symbol,
    value: *const ast.Expr,
};

fn expectSet(expr: *const ast.Expr) !SetInfo {
    return switch (expr.*) {
        .set => |set| .{
            .object = set.object,
            .name = set.name,
            .value = set.value,
        },
        else => error.ExpectedSet,
    };
}

fn containsTag(tags: []const Token.Tag, tag: Token.Tag) bool {
    for (tags) |candidate| {
        if (candidate == tag) return true;
    }
    return false;
}

test "parses an empty program" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "// nothing here\n");
    try std.testing.expectEqual(@as(usize, 0), parsed.stmts.len);
}

test "parses literals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "nil; true; false; \"hello\"; 42.5;");
    try std.testing.expectEqual(@as(usize, 5), parsed.stmts.len);

    try expectLiteralTag(try expectExpression(parsed.stmts[0]), .nil);
    try std.testing.expectEqual(true, try expectBoolean(try expectExpression(parsed.stmts[1])));
    try std.testing.expectEqual(false, try expectBoolean(try expectExpression(parsed.stmts[2])));
    try std.testing.expectEqualStrings("hello", try expectString(try expectExpression(parsed.stmts[3])));
    try std.testing.expectEqual(@as(f64, 42.5), try expectNumber(try expectExpression(parsed.stmts[4])));
}

test "respects binary operator precedence" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "1 + 2 * 3 == 7;");
    const root = try expectBinary(try expectExpression(parsed.stmts[0]));
    try std.testing.expectEqual(ast.BinaryOp.equal, root.op);

    const addition = try expectBinary(root.left);
    try std.testing.expectEqual(ast.BinaryOp.add, addition.op);
    try std.testing.expectEqual(@as(f64, 1), try expectNumber(addition.left));

    const multiplication = try expectBinary(addition.right);
    try std.testing.expectEqual(ast.BinaryOp.multiply, multiplication.op);
    try std.testing.expectEqual(@as(f64, 2), try expectNumber(multiplication.left));
    try std.testing.expectEqual(@as(f64, 3), try expectNumber(multiplication.right));

    try std.testing.expectEqual(@as(f64, 7), try expectNumber(root.right));
}

test "binary operators are left-associative" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "10 / 5 * 2;");
    const root = try expectBinary(try expectExpression(parsed.stmts[0]));
    try std.testing.expectEqual(ast.BinaryOp.multiply, root.op);

    const division = try expectBinary(root.left);
    try std.testing.expectEqual(ast.BinaryOp.divide, division.op);
    try std.testing.expectEqual(@as(f64, 10), try expectNumber(division.left));
    try std.testing.expectEqual(@as(f64, 5), try expectNumber(division.right));
    try std.testing.expectEqual(@as(f64, 2), try expectNumber(root.right));
}

test "parses unary operators" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "!-true;");
    const bang = try expectUnary(try expectExpression(parsed.stmts[0]));
    try std.testing.expectEqual(ast.UnaryOp.bang, bang.op);

    const minus = try expectUnary(bang.operand);
    try std.testing.expectEqual(ast.UnaryOp.minus, minus.op);
    try std.testing.expectEqual(true, try expectBoolean(minus.operand));
}

test "logical operators bind looser than equality" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "a or b and c == d;");
    const root = try expectLogical(try expectExpression(parsed.stmts[0]));
    try std.testing.expectEqual(ast.LogicalOp.@"or", root.op);
    try std.testing.expectEqualStrings("a", parsed.str(try expectVariable(root.left)));

    const and_expr = try expectLogical(root.right);
    try std.testing.expectEqual(ast.LogicalOp.@"and", and_expr.op);
    try std.testing.expectEqualStrings("b", parsed.str(try expectVariable(and_expr.left)));

    const equality_expr = try expectBinary(and_expr.right);
    try std.testing.expectEqual(ast.BinaryOp.equal, equality_expr.op);
}

test "assignment is right-associative" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "a = b = c;");
    const outer = try expectAssign(try expectExpression(parsed.stmts[0]));
    try std.testing.expectEqualStrings("a", parsed.str(outer.name));

    const inner = try expectAssign(outer.value);
    try std.testing.expectEqualStrings("b", parsed.str(inner.name));
    try std.testing.expectEqualStrings("c", parsed.str(try expectVariable(inner.value)));
}

test "assignment to a field produces a set" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "obj.field = value;");
    const set = try expectSet(try expectExpression(parsed.stmts[0]));
    try std.testing.expectEqualStrings("field", parsed.str(set.name));
    try std.testing.expectEqualStrings("obj", parsed.str(try expectVariable(set.object)));
    try std.testing.expectEqualStrings("value", parsed.str(try expectVariable(set.value)));
}

test "rejects invalid assignment targets" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var tokenizer: Tokenizer = .init("a + b = c;");
    const tokens = try tokenizer.tokenize(allocator);
    var symbols = try Symbols.init(allocator);
    var parser: Parser = .init(allocator, tokens, &symbols);

    try std.testing.expectError(error.ParseError, parser.parse());
    const diagnostic = parser.diagnostic.?;
    try std.testing.expectEqual(
        std.meta.Tag(Diagnostic.Item).invalid_assignment_target,
        std.meta.activeTag(diagnostic.item),
    );
    try std.testing.expectEqual(@as(usize, 1), diagnostic.position.line);
    try std.testing.expectEqual(@as(usize, 7), diagnostic.position.column);
}

test "parses call and field chains" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "foo(1, 2)(3).bar;");
    const get = try expectGet(try expectExpression(parsed.stmts[0]));
    try std.testing.expectEqualStrings("bar", parsed.str(get.name));

    const inner_call = try expectCall(get.object);
    try std.testing.expectEqual(@as(usize, 1), inner_call.arguments.len);
    try std.testing.expectEqual(@as(f64, 3), try expectNumber(inner_call.arguments[0]));

    const outer_call = try expectCall(inner_call.callee);
    try std.testing.expectEqual(@as(usize, 2), outer_call.arguments.len);
    try std.testing.expectEqual(@as(f64, 1), try expectNumber(outer_call.arguments[0]));
    try std.testing.expectEqual(@as(f64, 2), try expectNumber(outer_call.arguments[1]));
    try std.testing.expectEqualStrings("foo", parsed.str(try expectVariable(outer_call.callee)));
}

test "parses var declarations and blocks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "{ var x = 1; var y; { print x; } }");
    const outer = try expectBlock(parsed.stmts[0]);
    try std.testing.expectEqual(@as(usize, 3), outer.len);

    const x = try expectVarDecl(outer[0]);
    try std.testing.expectEqualStrings("x", parsed.str(x.name));
    try std.testing.expectEqual(@as(f64, 1), try expectNumber(x.initializer.?));

    const y = try expectVarDecl(outer[1]);
    try std.testing.expectEqualStrings("y", parsed.str(y.name));
    try std.testing.expect(y.initializer == null);

    const inner = try expectBlock(outer[2]);
    try std.testing.expectEqual(@as(usize, 1), inner.len);
    try std.testing.expectEqualStrings("x", parsed.str(try expectVariable(try expectPrint(inner[0]))));
}

test "parses if and while statements" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(
        &arena,
        "if (a < b) print a; else print b; while (i < 3) i = i + 1;",
    );
    try std.testing.expectEqual(@as(usize, 2), parsed.stmts.len);

    const if_stmt = try expectIf(parsed.stmts[0]);
    const condition = try expectBinary(if_stmt.condition);
    try std.testing.expectEqual(ast.BinaryOp.less, condition.op);
    try std.testing.expectEqualStrings("a", parsed.str(try expectVariable(try expectPrint(if_stmt.then_branch.*))));
    try std.testing.expectEqualStrings("b", parsed.str(try expectVariable(try expectPrint(if_stmt.else_branch.?.*))));

    const while_stmt = try expectWhile(parsed.stmts[1]);
    const while_condition = try expectBinary(while_stmt.condition);
    try std.testing.expectEqual(ast.BinaryOp.less, while_condition.op);

    const increment = try expectAssign(try expectExpression(while_stmt.body.*));
    try std.testing.expectEqualStrings("i", parsed.str(increment.name));
}

test "desugars for loops" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "for (var i = 0; i < 3; i = i + 1) print i;");
    const outer = try expectBlock(parsed.stmts[0]);
    try std.testing.expectEqual(@as(usize, 2), outer.len);

    const initializer = try expectVarDecl(outer[0]);
    try std.testing.expectEqualStrings("i", parsed.str(initializer.name));
    try std.testing.expectEqual(@as(f64, 0), try expectNumber(initializer.initializer.?));

    const loop = try expectWhile(outer[1]);
    const condition = try expectBinary(loop.condition);
    try std.testing.expectEqual(ast.BinaryOp.less, condition.op);

    const body = try expectBlock(loop.body.*);
    try std.testing.expectEqual(@as(usize, 2), body.len);
    try std.testing.expectEqualStrings("i", parsed.str(try expectVariable(try expectPrint(body[0]))));

    const increment = try expectAssign(try expectExpression(body[1]));
    try std.testing.expectEqualStrings("i", parsed.str(increment.name));
    const addition = try expectBinary(increment.value);
    try std.testing.expectEqual(ast.BinaryOp.add, addition.op);
}

test "desugars a bare for loop condition to true" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "for (;;) print 1;");
    const loop = try expectWhile(parsed.stmts[0]);
    try std.testing.expectEqual(true, try expectBoolean(loop.condition));
}

test "parses function declarations" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(
        &arena,
        "fun add(a, b) { var sum = a + b; return sum; }",
    );
    const add_decl = try expectFunction(parsed.stmts[0]);
    try std.testing.expectEqualStrings("add", parsed.str(add_decl.name));
    try std.testing.expectEqual(@as(usize, 2), add_decl.parameters.len);
    try std.testing.expectEqualStrings("a", parsed.str(add_decl.parameters[0]));
    try std.testing.expectEqualStrings("b", parsed.str(add_decl.parameters[1]));

    try std.testing.expectEqual(@as(usize, 2), add_decl.body.len);
    const sum = try expectVarDecl(add_decl.body[0]);
    try std.testing.expectEqualStrings("sum", parsed.str(sum.name));
    const addition = try expectBinary(sum.initializer.?);
    try std.testing.expectEqual(ast.BinaryOp.add, addition.op);

    const returned = switch (add_decl.body[1]) {
        .return_stmt => |value| value orelse return error.ExpectedReturnValue,
        else => return error.ExpectedReturnStatement,
    };
    try std.testing.expectEqualStrings("sum", parsed.str(try expectVariable(returned)));
}

test "parses class declarations" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(
        &arena,
        "class Foo < Bar { init() { this.x = 1; } method() { return super.method(); } }",
    );
    const class = try expectClass(parsed.stmts[0]);
    try std.testing.expectEqualStrings("Foo", parsed.str(class.name));
    try std.testing.expectEqualStrings("Bar", parsed.str(try expectVariable(class.superclass.?)));
    try std.testing.expectEqual(@as(usize, 2), class.methods.len);

    const init_method = class.methods[0];
    try std.testing.expectEqualStrings("init", parsed.str(init_method.name));
    try std.testing.expectEqual(@as(usize, 0), init_method.parameters.len);

    const set = try expectSet(try expectExpression(init_method.body[0]));
    try std.testing.expectEqualStrings("x", parsed.str(set.name));
    try std.testing.expectEqual(
        std.meta.Tag(ast.Expr).this,
        std.meta.activeTag(set.object.*),
    );
    try std.testing.expectEqual(@as(f64, 1), try expectNumber(set.value));

    const method = class.methods[1];
    try std.testing.expectEqualStrings("method", parsed.str(method.name));
    const returned = switch (method.body[0]) {
        .return_stmt => |value| value orelse return error.ExpectedReturnValue,
        else => return error.ExpectedReturnStatement,
    };
    const super_call = try expectCall(returned);
    try std.testing.expectEqualStrings("method", parsed.str(try expectSuper(super_call.callee)));
    try std.testing.expectEqual(@as(usize, 0), super_call.arguments.len);
}

test "reports a missing semicolon" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var tokenizer: Tokenizer = .init("print 1");
    const tokens = try tokenizer.tokenize(allocator);
    var symbols = try Symbols.init(allocator);
    var parser: Parser = .init(allocator, tokens, &symbols);

    try std.testing.expectError(error.ParseError, parser.parse());
    const diagnostic = parser.diagnostic.?;
    try std.testing.expectEqual(
        std.meta.Tag(Diagnostic.Item).unexpected_token,
        std.meta.activeTag(diagnostic.item),
    );

    const unexpected = diagnostic.item.unexpected_token;
    try std.testing.expectEqual(Token.Tag.eof, unexpected.found.tag);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.position.line);
    try std.testing.expectEqual(@as(usize, 8), diagnostic.position.column);
    try std.testing.expect(containsTag(unexpected.expected, .semicolon));
}

test "reports a missing expression" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var tokenizer: Tokenizer = .init("var x = ;");
    const tokens = try tokenizer.tokenize(allocator);
    var symbols = try Symbols.init(allocator);
    var parser: Parser = .init(allocator, tokens, &symbols);

    try std.testing.expectError(error.ParseError, parser.parse());
    const unexpected = parser.diagnostic.?.item.unexpected_token;
    try std.testing.expectEqual(Token.Tag.semicolon, unexpected.found.tag);
    try std.testing.expect(containsTag(unexpected.expected, .number));
}

test "reports an unclosed grouping" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var tokenizer: Tokenizer = .init("(1 + 2;");
    const tokens = try tokenizer.tokenize(allocator);
    var symbols = try Symbols.init(allocator);
    var parser: Parser = .init(allocator, tokens, &symbols);

    try std.testing.expectError(error.ParseError, parser.parse());
    const diagnostic = parser.diagnostic.?;
    const unexpected = diagnostic.item.unexpected_token;
    try std.testing.expectEqual(Token.Tag.semicolon, unexpected.found.tag);
    try std.testing.expectEqual(@as(usize, 7), diagnostic.position.column);
    try std.testing.expect(containsTag(unexpected.expected, .rparen));
}

test "parses a small program" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const source =
        \\// add two numbers
        \\var a = 1;
        \\var b = 2;
        \\print a + b;
    ;
    const parsed = try parseTest(&arena, source);
    try std.testing.expectEqual(@as(usize, 3), parsed.stmts.len);

    const a = try expectVarDecl(parsed.stmts[0]);
    try std.testing.expectEqualStrings("a", parsed.str(a.name));
    const b = try expectVarDecl(parsed.stmts[1]);
    try std.testing.expectEqualStrings("b", parsed.str(b.name));

    const addition = try expectBinary(try expectPrint(parsed.stmts[2]));
    try std.testing.expectEqual(ast.BinaryOp.add, addition.op);
    try std.testing.expectEqualStrings("a", parsed.str(try expectVariable(addition.left)));
    try std.testing.expectEqualStrings("b", parsed.str(try expectVariable(addition.right)));
}

test "parses integer literals and reports integer overflow diagnostics" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, "0i; 42i; 9223372036854775807I;");
    try std.testing.expectEqual(@as(i64, 0), try expectInteger(try expectExpression(parsed.stmts[0])));
    try std.testing.expectEqual(@as(i64, 42), try expectInteger(try expectExpression(parsed.stmts[1])));
    try std.testing.expectEqual(std.math.maxInt(i64), try expectInteger(try expectExpression(parsed.stmts[2])));

    const allocator = arena.allocator();
    var tokenizer: Tokenizer = .init("9223372036854775808i;");
    const tokens = try tokenizer.tokenize(allocator);
    var symbols = try Symbols.init(allocator);
    var parser: Parser = .init(allocator, tokens, &symbols);

    try std.testing.expectError(error.ParseError, parser.parse());
    const diagnostic = parser.diagnostic.?;
    try std.testing.expectEqual(@as(usize, 1), diagnostic.position.line);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.position.column);
    try std.testing.expectEqualStrings("9223372036854775808i", diagnostic.item.integer_overflow.lexeme);
}

test "parses symbol literals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseTest(&arena, ":add; :.x; :=x; :\"+\";");
    try std.testing.expectEqual(@as(usize, 4), parsed.stmts.len);

    const expected = [_][]const u8{ "add", ".x", "=x", "+" };
    for (expected, 0..) |want, i| {
        const lit = try expectLiteral(try expectExpression(parsed.stmts[i]));
        try std.testing.expectEqualStrings(want, parsed.str(lit.symbol));
    }
}
