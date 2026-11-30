//! Recursive-descent parser for the Lox programming language.
//!
//! Implements the grammar from Crafting Interpreters, Appendix I:
//! https://craftinginterpreters.com/appendix-i.html

const std = @import("std");

const Parser = @This();
const ast = @import("ast.zig");
const Diagnostic = @import("Diagnostic.zig");
const Token = @import("token.zig").Token;
const Tokenizer = @import("Tokenizer.zig");

const Allocator = std.mem.Allocator;

allocator: Allocator,
/// Must be non-empty and end with an `.eof` token.
tokens: []const Token,
current: usize = 0,
/// Set when `parse` returns `error.ParseError`.
diagnostic: ?Diagnostic = null,

/// `ParseError` reports the first syntax error; `OutOfMemory` is forwarded
/// from the AST allocator.
pub const Error = Allocator.Error || error{ParseError};

pub fn init(allocator: Allocator, tokens: []const Token) Parser {
    std.debug.assert(tokens.len > 0);
    std.debug.assert(tokens[tokens.len - 1].tag == .eof);
    return .{
        .allocator = allocator,
        .tokens = tokens,
    };
}

pub fn parse(self: *Parser) Error![]const ast.Stmt {
    self.diagnostic = null;

    var statements: std.ArrayList(ast.Stmt) = .empty;
    errdefer statements.deinit(self.allocator);

    while (!self.isAtEnd()) {
        try statements.append(self.allocator, try self.declaration());
    }
    return statements.toOwnedSlice(self.allocator);
}

fn declaration(self: *Parser) Error!ast.Stmt {
    if (self.match(&.{.class})) return self.classDeclaration();
    if (self.match(&.{.fun})) return self.functionDeclaration();
    if (self.match(&.{.@"var"})) return self.varDeclaration();
    return self.statement();
}

fn classDeclaration(self: *Parser) Error!ast.Stmt {
    const name = try self.consume(.identifier, &.{.identifier});

    var superclass: ?*const ast.Expr = null;
    if (self.match(&.{.less})) {
        const superclass_name = try self.consume(.identifier, &.{.identifier});
        superclass = try self.newExpr(.{ .variable = superclass_name.lexeme });
    }

    _ = try self.consume(.lbrace, &.{.lbrace});

    var methods: std.ArrayList(ast.Function) = .empty;
    errdefer methods.deinit(self.allocator);
    while (!self.check(.rbrace) and !self.isAtEnd()) {
        try methods.append(self.allocator, try self.function());
    }
    _ = try self.consume(.rbrace, &.{.rbrace});

    return .{ .class = .{
        .name = name.lexeme,
        .superclass = superclass,
        .methods = try methods.toOwnedSlice(self.allocator),
    } };
}

fn functionDeclaration(self: *Parser) Error!ast.Stmt {
    return .{ .function = try self.function() };
}

fn function(self: *Parser) Error!ast.Function {
    const name = try self.consume(.identifier, &.{.identifier});
    _ = try self.consume(.lparen, &.{.lparen});

    var parameters: std.ArrayList([]const u8) = .empty;
    errdefer parameters.deinit(self.allocator);
    if (!self.check(.rparen)) {
        while (true) {
            const parameter = try self.consume(.identifier, &.{.identifier});
            try parameters.append(self.allocator, parameter.lexeme);
            if (!self.match(&.{.comma})) break;
        }
    }
    _ = try self.consume(.rparen, &.{.rparen});

    return .{
        .name = name.lexeme,
        .parameters = try parameters.toOwnedSlice(self.allocator),
        .body = try self.block(),
    };
}

fn varDeclaration(self: *Parser) Error!ast.Stmt {
    const name = try self.consume(.identifier, &.{.identifier});

    var initializer: ?*const ast.Expr = null;
    if (self.match(&.{.equal})) initializer = try self.expression();
    _ = try self.consume(.semicolon, &.{.semicolon});

    return .{ .var_decl = .{
        .name = name.lexeme,
        .initializer = initializer,
    } };
}

fn statement(self: *Parser) Error!ast.Stmt {
    if (self.match(&.{.@"for"})) return self.forStatement();
    if (self.match(&.{.@"if"})) return self.ifStatement();
    if (self.match(&.{.print})) return self.printStatement();
    if (self.match(&.{.@"return"})) return self.returnStatement();
    if (self.match(&.{.@"while"})) return self.whileStatement();
    if (self.match(&.{.lbrace})) return .{ .block = try self.blockBody() };
    return self.expressionStatement();
}

fn forStatement(self: *Parser) Error!ast.Stmt {
    _ = try self.consume(.lparen, &.{.lparen});

    var initializer: ?ast.Stmt = null;
    if (!self.match(&.{.semicolon})) {
        if (self.match(&.{.@"var"})) {
            initializer = try self.varDeclaration();
        } else {
            initializer = try self.expressionStatement();
        }
    }

    var condition: ?*const ast.Expr = null;
    if (!self.check(.semicolon)) condition = try self.expression();
    _ = try self.consume(.semicolon, &.{.semicolon});

    var increment: ?*const ast.Expr = null;
    if (!self.check(.rparen)) increment = try self.expression();
    _ = try self.consume(.rparen, &.{.rparen});

    var body = try self.statement();

    if (increment) |increment_expr| {
        const statements = try self.allocator.alloc(ast.Stmt, 2);
        statements[0] = body;
        statements[1] = .{ .expression = increment_expr };
        body = .{ .block = statements };
    }

    const condition_expr = condition orelse
        try self.newExpr(.{ .literal = .{ .boolean = true } });
    const loop_body = try self.newStmt(body);
    body = .{ .while_stmt = .{
        .condition = condition_expr,
        .body = loop_body,
    } };

    if (initializer) |initializer_stmt| {
        const statements = try self.allocator.alloc(ast.Stmt, 2);
        statements[0] = initializer_stmt;
        statements[1] = body;
        body = .{ .block = statements };
    }

    return body;
}

fn ifStatement(self: *Parser) Error!ast.Stmt {
    _ = try self.consume(.lparen, &.{.lparen});
    const condition = try self.expression();
    _ = try self.consume(.rparen, &.{.rparen});

    const then_branch = try self.newStmt(try self.statement());
    var else_branch: ?*const ast.Stmt = null;
    if (self.match(&.{.@"else"})) {
        else_branch = try self.newStmt(try self.statement());
    }

    return .{ .if_stmt = .{
        .condition = condition,
        .then_branch = then_branch,
        .else_branch = else_branch,
    } };
}

fn printStatement(self: *Parser) Error!ast.Stmt {
    const value = try self.expression();
    _ = try self.consume(.semicolon, &.{.semicolon});
    return .{ .print = value };
}

fn returnStatement(self: *Parser) Error!ast.Stmt {
    var value: ?*const ast.Expr = null;
    if (!self.check(.semicolon)) value = try self.expression();
    _ = try self.consume(.semicolon, &.{.semicolon});
    return .{ .return_stmt = value };
}

fn whileStatement(self: *Parser) Error!ast.Stmt {
    _ = try self.consume(.lparen, &.{.lparen});
    const condition = try self.expression();
    _ = try self.consume(.rparen, &.{.rparen});
    const body = try self.newStmt(try self.statement());
    return .{ .while_stmt = .{ .condition = condition, .body = body } };
}

fn expressionStatement(self: *Parser) Error!ast.Stmt {
    const expr = try self.expression();
    _ = try self.consume(.semicolon, &.{.semicolon});
    return .{ .expression = expr };
}

fn block(self: *Parser) Error![]const ast.Stmt {
    _ = try self.consume(.lbrace, &.{.lbrace});
    return self.blockBody();
}

fn blockBody(self: *Parser) Error![]const ast.Stmt {
    var statements: std.ArrayList(ast.Stmt) = .empty;
    errdefer statements.deinit(self.allocator);

    while (!self.check(.rbrace) and !self.isAtEnd()) {
        try statements.append(self.allocator, try self.declaration());
    }
    _ = try self.consume(.rbrace, &.{.rbrace});
    return statements.toOwnedSlice(self.allocator);
}

fn expression(self: *Parser) Error!*const ast.Expr {
    return self.assignment();
}

fn assignment(self: *Parser) Error!*const ast.Expr {
    const expr = try self.logicalOr();

    if (self.match(&.{.equal})) {
        const equals = self.previous();
        const value = try self.assignment();

        return switch (expr.*) {
            .variable => |name| self.newExpr(.{ .assign = .{ .name = name, .value = value } }),
            .get => |get| self.newExpr(.{ .set = .{
                .object = get.object,
                .name = get.name,
                .value = value,
            } }),
            else => self.failAt(equals, .invalid_assignment_target),
        };
    }

    return expr;
}

fn logicalOr(self: *Parser) Error!*const ast.Expr {
    var expr = try self.logicalAnd();
    while (self.match(&.{.@"or"})) {
        const right = try self.logicalAnd();
        expr = try self.newExpr(.{ .logical = .{
            .left = expr,
            .op = .@"or",
            .right = right,
        } });
    }
    return expr;
}

fn logicalAnd(self: *Parser) Error!*const ast.Expr {
    var expr = try self.equality();
    while (self.match(&.{.@"and"})) {
        const right = try self.equality();
        expr = try self.newExpr(.{ .logical = .{
            .left = expr,
            .op = .@"and",
            .right = right,
        } });
    }
    return expr;
}

fn equality(self: *Parser) Error!*const ast.Expr {
    var expr = try self.comparison();

    while (self.match(&.{ .bang_equal, .equal_equal })) {
        const op: ast.BinaryOp = switch (self.previous().tag) {
            .bang_equal => .not_equal,
            .equal_equal => .equal,
            else => unreachable,
        };
        const right = try self.comparison();
        expr = try self.newExpr(.{ .binary = .{
            .left = expr,
            .op = op,
            .right = right,
        } });
    }
    return expr;
}

fn comparison(self: *Parser) Error!*const ast.Expr {
    var expr = try self.term();

    while (self.match(&.{ .greater, .greater_equal, .less, .less_equal })) {
        const op: ast.BinaryOp = switch (self.previous().tag) {
            .greater => .greater,
            .greater_equal => .greater_equal,
            .less => .less,
            .less_equal => .less_equal,
            else => unreachable,
        };
        const right = try self.term();
        expr = try self.newExpr(.{ .binary = .{
            .left = expr,
            .op = op,
            .right = right,
        } });
    }
    return expr;
}

fn term(self: *Parser) Error!*const ast.Expr {
    var expr = try self.factor();

    while (self.match(&.{ .minus, .plus })) {
        const op: ast.BinaryOp = switch (self.previous().tag) {
            .minus => .subtract,
            .plus => .add,
            else => unreachable,
        };
        const right = try self.factor();
        expr = try self.newExpr(.{ .binary = .{
            .left = expr,
            .op = op,
            .right = right,
        } });
    }
    return expr;
}

fn factor(self: *Parser) Error!*const ast.Expr {
    var expr = try self.unary();

    while (self.match(&.{ .slash, .star })) {
        const op: ast.BinaryOp = switch (self.previous().tag) {
            .slash => .divide,
            .star => .multiply,
            else => unreachable,
        };
        const right = try self.unary();
        expr = try self.newExpr(.{ .binary = .{
            .left = expr,
            .op = op,
            .right = right,
        } });
    }
    return expr;
}

fn unary(self: *Parser) Error!*const ast.Expr {
    if (self.match(&.{ .bang, .minus })) {
        const op: ast.UnaryOp = switch (self.previous().tag) {
            .bang => .bang,
            .minus => .minus,
            else => unreachable,
        };
        const operand = try self.unary();
        return self.newExpr(.{ .unary = .{ .op = op, .operand = operand } });
    }
    return self.call();
}

fn call(self: *Parser) Error!*const ast.Expr {
    var expr = try self.primary();

    while (true) {
        if (self.match(&.{.lparen})) {
            expr = try self.finishCall(expr);
        } else if (self.match(&.{.dot})) {
            const name = try self.consume(.identifier, &.{.identifier});
            expr = try self.newExpr(.{ .get = .{ .object = expr, .name = name.lexeme } });
        } else break;
    }

    return expr;
}

fn finishCall(self: *Parser, callee: *const ast.Expr) Error!*const ast.Expr {
    var arguments: std.ArrayList(*const ast.Expr) = .empty;
    errdefer arguments.deinit(self.allocator);

    if (!self.check(.rparen)) {
        while (true) {
            try arguments.append(self.allocator, try self.expression());
            if (!self.match(&.{.comma})) break;
        }
    }
    _ = try self.consume(.rparen, &.{.rparen});

    return self.newExpr(.{ .call = .{
        .callee = callee,
        .arguments = try arguments.toOwnedSlice(self.allocator),
    } });
}

fn primary(self: *Parser) Error!*const ast.Expr {
    if (self.match(&.{.false})) {
        return self.newExpr(.{ .literal = .{ .boolean = false } });
    }
    if (self.match(&.{.true})) {
        return self.newExpr(.{ .literal = .{ .boolean = true } });
    }
    if (self.match(&.{.nil})) {
        return self.newExpr(.{ .literal = .nil });
    }
    if (self.match(&.{.number})) {
        const token = self.previous();
        const value = std.fmt.parseFloat(f64, token.lexeme) catch unreachable;
        return self.newExpr(.{ .literal = .{ .number = value } });
    }
    if (self.match(&.{.string})) {
        const token = self.previous();
        return self.newExpr(.{ .literal = .{
            .string = token.lexeme[1 .. token.lexeme.len - 1],
        } });
    }
    if (self.match(&.{.identifier})) {
        return self.newExpr(.{ .variable = self.previous().lexeme });
    }
    if (self.match(&.{.this})) {
        return self.newExpr(.this);
    }
    if (self.match(&.{.super})) {
        _ = try self.consume(.dot, &.{.dot});
        const method = try self.consume(.identifier, &.{.identifier});
        return self.newExpr(.{ .super = method.lexeme });
    }
    if (self.match(&.{.lparen})) {
        const expr = try self.expression();
        _ = try self.consume(.rparen, &.{.rparen});
        return self.newExpr(.{ .grouping = expr });
    }

    return self.failUnexpected(&.{
        .false,  .true,   .nil,        .this,   .super,
        .number, .string, .identifier, .lparen,
    });
}

fn newExpr(self: *Parser, expr: ast.Expr) Error!*const ast.Expr {
    const node = try self.allocator.create(ast.Expr);
    node.* = expr;
    return node;
}

fn newStmt(self: *Parser, stmt: ast.Stmt) Error!*const ast.Stmt {
    const node = try self.allocator.create(ast.Stmt);
    node.* = stmt;
    return node;
}

fn peek(self: *const Parser) Token {
    return self.tokens[self.current];
}

fn previous(self: *const Parser) Token {
    return self.tokens[self.current - 1];
}

fn isAtEnd(self: *const Parser) bool {
    return self.peek().tag == .eof;
}

fn check(self: *const Parser, tag: Token.Tag) bool {
    return self.peek().tag == tag;
}

fn advance(self: *Parser) Token {
    const token = self.peek();
    if (!self.isAtEnd()) self.current += 1;
    return token;
}

fn match(self: *Parser, tags: []const Token.Tag) bool {
    for (tags) |tag| {
        if (self.check(tag)) {
            _ = self.advance();
            return true;
        }
    }
    return false;
}

fn consume(self: *Parser, tag: Token.Tag, expected: []const Token.Tag) Error!Token {
    if (self.check(tag)) return self.advance();
    return self.failUnexpected(expected);
}

fn failUnexpected(self: *Parser, expected: []const Token.Tag) Error {
    const found = self.peek();
    self.diagnostic = .{
        .position = .{ .line = found.line, .column = found.column },
        .item = .{ .unexpected_token = .{ .expected = expected, .found = found } },
    };
    return error.ParseError;
}

fn failAt(self: *Parser, token: Token, item: Diagnostic.Item) Error {
    self.diagnostic = .{
        .position = .{ .line = token.line, .column = token.column },
        .item = item,
    };
    return error.ParseError;
}

// Tests

fn parseTest(arena: *std.heap.ArenaAllocator, source: []const u8) ![]const ast.Stmt {
    const allocator = arena.allocator();
    var tokenizer: Tokenizer = .init(source);
    const tokens = try tokenizer.tokenize(allocator);
    var parser: Parser = .init(allocator, tokens);
    return parser.parse();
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
    return switch (stmt) {
        .print => |expr| expr,
        else => error.ExpectedPrintStatement,
    };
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

fn expectString(expr: *const ast.Expr) ![]const u8 {
    return switch (try expectLiteral(expr)) {
        .string => |value| value,
        else => error.ExpectedString,
    };
}

fn expectVariable(expr: *const ast.Expr) ![]const u8 {
    return switch (expr.*) {
        .variable => |name| name,
        else => error.ExpectedVariable,
    };
}

fn expectSuper(expr: *const ast.Expr) ![]const u8 {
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
    name: []const u8,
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
    arguments: []const *const ast.Expr,
};

fn expectCall(expr: *const ast.Expr) !CallInfo {
    return switch (expr.*) {
        .call => |node| .{ .callee = node.callee, .arguments = node.arguments },
        else => error.ExpectedCall,
    };
}

const GetInfo = struct {
    object: *const ast.Expr,
    name: []const u8,
};

fn expectGet(expr: *const ast.Expr) !GetInfo {
    return switch (expr.*) {
        .get => |get| .{ .object = get.object, .name = get.name },
        else => error.ExpectedGet,
    };
}

const SetInfo = struct {
    object: *const ast.Expr,
    name: []const u8,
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

    const statements = try parseTest(&arena, "// nothing here\n");
    try std.testing.expectEqual(@as(usize, 0), statements.len);
}

test "parses literals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const statements = try parseTest(&arena, "nil; true; false; \"hello\"; 42.5;");
    try std.testing.expectEqual(@as(usize, 5), statements.len);

    try expectLiteralTag(try expectExpression(statements[0]), .nil);
    try std.testing.expectEqual(true, try expectBoolean(try expectExpression(statements[1])));
    try std.testing.expectEqual(false, try expectBoolean(try expectExpression(statements[2])));
    try std.testing.expectEqualStrings("hello", try expectString(try expectExpression(statements[3])));
    try std.testing.expectEqual(@as(f64, 42.5), try expectNumber(try expectExpression(statements[4])));
}

test "respects binary operator precedence" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const statements = try parseTest(&arena, "1 + 2 * 3 == 7;");
    const root = try expectBinary(try expectExpression(statements[0]));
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

    const statements = try parseTest(&arena, "10 / 5 * 2;");
    const root = try expectBinary(try expectExpression(statements[0]));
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

    const statements = try parseTest(&arena, "!-true;");
    const bang = try expectUnary(try expectExpression(statements[0]));
    try std.testing.expectEqual(ast.UnaryOp.bang, bang.op);

    const minus = try expectUnary(bang.operand);
    try std.testing.expectEqual(ast.UnaryOp.minus, minus.op);
    try std.testing.expectEqual(true, try expectBoolean(minus.operand));
}

test "logical operators bind looser than equality" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const statements = try parseTest(&arena, "a or b and c == d;");
    const root = try expectLogical(try expectExpression(statements[0]));
    try std.testing.expectEqual(ast.LogicalOp.@"or", root.op);
    try std.testing.expectEqualStrings("a", try expectVariable(root.left));

    const and_expr = try expectLogical(root.right);
    try std.testing.expectEqual(ast.LogicalOp.@"and", and_expr.op);
    try std.testing.expectEqualStrings("b", try expectVariable(and_expr.left));

    const equality_expr = try expectBinary(and_expr.right);
    try std.testing.expectEqual(ast.BinaryOp.equal, equality_expr.op);
}

test "assignment is right-associative" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const statements = try parseTest(&arena, "a = b = c;");
    const outer = try expectAssign(try expectExpression(statements[0]));
    try std.testing.expectEqualStrings("a", outer.name);

    const inner = try expectAssign(outer.value);
    try std.testing.expectEqualStrings("b", inner.name);
    try std.testing.expectEqualStrings("c", try expectVariable(inner.value));
}

test "assignment to a field produces a set" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const statements = try parseTest(&arena, "obj.field = value;");
    const set = try expectSet(try expectExpression(statements[0]));
    try std.testing.expectEqualStrings("field", set.name);
    try std.testing.expectEqualStrings("obj", try expectVariable(set.object));
    try std.testing.expectEqualStrings("value", try expectVariable(set.value));
}

test "rejects invalid assignment targets" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var tokenizer: Tokenizer = .init("a + b = c;");
    const tokens = try tokenizer.tokenize(allocator);
    var parser: Parser = .init(allocator, tokens);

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

    const statements = try parseTest(&arena, "foo(1, 2)(3).bar;");
    const get = try expectGet(try expectExpression(statements[0]));
    try std.testing.expectEqualStrings("bar", get.name);

    const inner_call = try expectCall(get.object);
    try std.testing.expectEqual(@as(usize, 1), inner_call.arguments.len);
    try std.testing.expectEqual(@as(f64, 3), try expectNumber(inner_call.arguments[0]));

    const outer_call = try expectCall(inner_call.callee);
    try std.testing.expectEqual(@as(usize, 2), outer_call.arguments.len);
    try std.testing.expectEqual(@as(f64, 1), try expectNumber(outer_call.arguments[0]));
    try std.testing.expectEqual(@as(f64, 2), try expectNumber(outer_call.arguments[1]));
    try std.testing.expectEqualStrings("foo", try expectVariable(outer_call.callee));
}

test "parses var declarations and blocks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const statements = try parseTest(&arena, "{ var x = 1; var y; { print x; } }");
    const outer = try expectBlock(statements[0]);
    try std.testing.expectEqual(@as(usize, 3), outer.len);

    const x = try expectVarDecl(outer[0]);
    try std.testing.expectEqualStrings("x", x.name);
    try std.testing.expectEqual(@as(f64, 1), try expectNumber(x.initializer.?));

    const y = try expectVarDecl(outer[1]);
    try std.testing.expectEqualStrings("y", y.name);
    try std.testing.expect(y.initializer == null);

    const inner = try expectBlock(outer[2]);
    try std.testing.expectEqual(@as(usize, 1), inner.len);
    try std.testing.expectEqualStrings("x", try expectVariable(try expectPrint(inner[0])));
}

test "parses if and while statements" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const statements = try parseTest(
        &arena,
        "if (a < b) print a; else print b; while (i < 3) i = i + 1;",
    );
    try std.testing.expectEqual(@as(usize, 2), statements.len);

    const if_stmt = try expectIf(statements[0]);
    const condition = try expectBinary(if_stmt.condition);
    try std.testing.expectEqual(ast.BinaryOp.less, condition.op);
    try std.testing.expectEqualStrings("a", try expectVariable(try expectPrint(if_stmt.then_branch.*)));
    try std.testing.expectEqualStrings("b", try expectVariable(try expectPrint(if_stmt.else_branch.?.*)));

    const while_stmt = try expectWhile(statements[1]);
    const while_condition = try expectBinary(while_stmt.condition);
    try std.testing.expectEqual(ast.BinaryOp.less, while_condition.op);

    const increment = try expectAssign(try expectExpression(while_stmt.body.*));
    try std.testing.expectEqualStrings("i", increment.name);
}

test "desugars for loops" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const statements = try parseTest(&arena, "for (var i = 0; i < 3; i = i + 1) print i;");
    const outer = try expectBlock(statements[0]);
    try std.testing.expectEqual(@as(usize, 2), outer.len);

    const initializer = try expectVarDecl(outer[0]);
    try std.testing.expectEqualStrings("i", initializer.name);
    try std.testing.expectEqual(@as(f64, 0), try expectNumber(initializer.initializer.?));

    const loop = try expectWhile(outer[1]);
    const condition = try expectBinary(loop.condition);
    try std.testing.expectEqual(ast.BinaryOp.less, condition.op);

    const body = try expectBlock(loop.body.*);
    try std.testing.expectEqual(@as(usize, 2), body.len);
    try std.testing.expectEqualStrings("i", try expectVariable(try expectPrint(body[0])));

    const increment = try expectAssign(try expectExpression(body[1]));
    try std.testing.expectEqualStrings("i", increment.name);
    const addition = try expectBinary(increment.value);
    try std.testing.expectEqual(ast.BinaryOp.add, addition.op);
}

test "desugars a bare for loop condition to true" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const statements = try parseTest(&arena, "for (;;) print 1;");
    const loop = try expectWhile(statements[0]);
    try std.testing.expectEqual(true, try expectBoolean(loop.condition));
}

test "parses function declarations" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const statements = try parseTest(
        &arena,
        "fun add(a, b) { var sum = a + b; return sum; }",
    );
    const add_decl = try expectFunction(statements[0]);
    try std.testing.expectEqualStrings("add", add_decl.name);
    try std.testing.expectEqual(@as(usize, 2), add_decl.parameters.len);
    try std.testing.expectEqualStrings("a", add_decl.parameters[0]);
    try std.testing.expectEqualStrings("b", add_decl.parameters[1]);

    try std.testing.expectEqual(@as(usize, 2), add_decl.body.len);
    const sum = try expectVarDecl(add_decl.body[0]);
    try std.testing.expectEqualStrings("sum", sum.name);
    const addition = try expectBinary(sum.initializer.?);
    try std.testing.expectEqual(ast.BinaryOp.add, addition.op);

    const returned = switch (add_decl.body[1]) {
        .return_stmt => |value| value orelse return error.ExpectedReturnValue,
        else => return error.ExpectedReturnStatement,
    };
    try std.testing.expectEqualStrings("sum", try expectVariable(returned));
}

test "parses class declarations" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const statements = try parseTest(
        &arena,
        "class Foo < Bar { init() { this.x = 1; } method() { return super.method(); } }",
    );
    const class = try expectClass(statements[0]);
    try std.testing.expectEqualStrings("Foo", class.name);
    try std.testing.expectEqualStrings("Bar", try expectVariable(class.superclass.?));
    try std.testing.expectEqual(@as(usize, 2), class.methods.len);

    const init_method = class.methods[0];
    try std.testing.expectEqualStrings("init", init_method.name);
    try std.testing.expectEqual(@as(usize, 0), init_method.parameters.len);

    const set = try expectSet(try expectExpression(init_method.body[0]));
    try std.testing.expectEqualStrings("x", set.name);
    try std.testing.expectEqual(
        std.meta.Tag(ast.Expr).this,
        std.meta.activeTag(set.object.*),
    );
    try std.testing.expectEqual(@as(f64, 1), try expectNumber(set.value));

    const method = class.methods[1];
    try std.testing.expectEqualStrings("method", method.name);
    const returned = switch (method.body[0]) {
        .return_stmt => |value| value orelse return error.ExpectedReturnValue,
        else => return error.ExpectedReturnStatement,
    };
    const super_call = try expectCall(returned);
    try std.testing.expectEqualStrings("method", try expectSuper(super_call.callee));
    try std.testing.expectEqual(@as(usize, 0), super_call.arguments.len);
}

test "reports a missing semicolon" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var tokenizer: Tokenizer = .init("print 1");
    const tokens = try tokenizer.tokenize(allocator);
    var parser: Parser = .init(allocator, tokens);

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
    var parser: Parser = .init(allocator, tokens);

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
    var parser: Parser = .init(allocator, tokens);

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
    const statements = try parseTest(&arena, source);
    try std.testing.expectEqual(@as(usize, 3), statements.len);

    const a = try expectVarDecl(statements[0]);
    try std.testing.expectEqualStrings("a", a.name);
    const b = try expectVarDecl(statements[1]);
    try std.testing.expectEqualStrings("b", b.name);

    const addition = try expectBinary(try expectPrint(statements[2]));
    try std.testing.expectEqual(ast.BinaryOp.add, addition.op);
    try std.testing.expectEqualStrings("a", try expectVariable(addition.left));
    try std.testing.expectEqualStrings("b", try expectVariable(addition.right));
}
