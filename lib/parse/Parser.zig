//! Recursive-descent parser for the Lox programming language.
//!
//! Implements the grammar from Crafting Interpreters, Appendix I:
//! https://craftinginterpreters.com/appendix-i.html
//! Interns all identifiers, member selectors, and `:symbol` literals into `Symbols`.

const std = @import("std");

const Parser = @This();
const Symbols = @import("../Symbols.zig");
const ast = @import("ast.zig");
const Diagnostic = @import("Diagnostic.zig");
const Token = @import("token.zig").Token;

const Allocator = std.mem.Allocator;
const Symbol = Symbols.Symbol;

allocator: Allocator,
symbols: *Symbols,
/// Allocator owning dynamic symbol spellings inside `symbols` (defaults to `allocator`).
symbols_gpa: Allocator,
/// Must be non-empty and end with an `.eof` token.
tokens: []const Token,
current: usize = 0,
/// When true, allows a final expression statement at EOF without a trailing `;`.
allow_trailing_expr: bool = false,
/// When true, allows class-body shorthand `name(params) { ... }` at top level (`class_eval`).
allow_method_shorthand: bool = false,
/// Set when `parse` returns `error.ParseError`.
diagnostic: ?Diagnostic = null,

/// `ParseError` reports the first syntax error; `OutOfMemory` is forwarded
/// from the AST or symbol allocator.
pub const Error = Allocator.Error || error{ParseError};

pub fn init(allocator: Allocator, tokens: []const Token, symbols: *Symbols) Parser {
    return initWithSymbolAllocator(allocator, allocator, tokens, symbols);
}

pub fn initWithSymbolAllocator(
    allocator: Allocator,
    symbols_gpa: Allocator,
    tokens: []const Token,
    symbols: *Symbols,
) Parser {
    std.debug.assert(tokens.len > 0);
    std.debug.assert(tokens[tokens.len - 1].tag == .eof);
    return .{
        .allocator = allocator,
        .symbols = symbols,
        .symbols_gpa = symbols_gpa,
        .tokens = tokens,
    };
}

inline fn internLexeme(self: *Parser, bytes: []const u8) Allocator.Error!Symbol {
    return self.symbols.intern(self.symbols_gpa, bytes);
}

pub fn parse(self: *Parser) Error![]const ast.Stmt {
    self.diagnostic = null;

    var statements: std.ArrayList(ast.Stmt) = .empty;
    errdefer statements.deinit(self.allocator);

    while (!self.isAtEnd()) {
        try statements.append(self.allocator, try self.topLevelDeclaration());
    }
    return statements.toOwnedSlice(self.allocator);
}

fn topLevelDeclaration(self: *Parser) Error!ast.Stmt {
    if (self.allow_method_shorthand and self.isMethodShorthand()) {
        return .{ .function = try self.function(true) };
    }
    return self.declaration();
}

/// Non-mutating lookahead for `memberName(param1, param2, ...) {` at top level of `class_eval`.
fn isMethodShorthand(self: *const Parser) bool {
    var i = self.current;
    if (i >= self.tokens.len) return false;
    const first = self.tokens[i].tag;
    if (first != .identifier and first != .print) return false;
    i += 1;
    if (i >= self.tokens.len or self.tokens[i].tag != .lparen) return false;
    i += 1;
    if (i < self.tokens.len and self.tokens[i].tag != .rparen) {
        while (true) {
            if (i >= self.tokens.len or self.tokens[i].tag != .identifier) return false;
            i += 1;
            if (i < self.tokens.len and self.tokens[i].tag == .comma) {
                i += 1;
                continue;
            }
            break;
        }
    }
    if (i >= self.tokens.len or self.tokens[i].tag != .rparen) return false;
    i += 1;
    return i < self.tokens.len and self.tokens[i].tag == .lbrace;
}

fn declaration(self: *Parser) Error!ast.Stmt {
    if (self.match(&.{.class})) return self.classDeclaration();
    if (self.match(&.{.fun})) return self.functionDeclaration();
    if (self.match(&.{.@"var"})) return self.varDeclaration();
    return self.statement();
}

fn classDeclaration(self: *Parser) Error!ast.Stmt {
    const name_tok = try self.consume(.identifier, &.{.identifier});
    const name = try self.internLexeme(name_tok.lexeme);

    var superclass: ?*const ast.Expr = null;
    if (self.match(&.{.less})) {
        const superclass_tok = try self.consume(.identifier, &.{.identifier});
        superclass = try self.newExpr(.{ .variable = try self.internLexeme(superclass_tok.lexeme) });
    }

    _ = try self.consume(.lbrace, &.{.lbrace});

    var methods: std.ArrayList(ast.Function) = .empty;
    errdefer methods.deinit(self.allocator);
    while (!self.check(.rbrace) and !self.isAtEnd()) {
        try methods.append(self.allocator, try self.function(true));
    }
    _ = try self.consume(.rbrace, &.{.rbrace});

    return .{ .class = .{
        .name = name,
        .superclass = superclass,
        .methods = try methods.toOwnedSlice(self.allocator),
    } };
}

fn functionDeclaration(self: *Parser) Error!ast.Stmt {
    return .{ .function = try self.function(self.allow_method_shorthand) };
}

fn function(self: *Parser, allow_member_keyword: bool) Error!ast.Function {
    const name_tok = if (allow_member_keyword)
        try self.consumeMemberName()
    else
        try self.consume(.identifier, &.{.identifier});
    const name = try self.internLexeme(name_tok.lexeme);
    _ = try self.consume(.lparen, &.{.lparen});

    var parameters: std.ArrayList(Symbol) = .empty;
    errdefer parameters.deinit(self.allocator);
    if (!self.check(.rparen)) {
        while (true) {
            const parameter = try self.consume(.identifier, &.{.identifier});
            try parameters.append(self.allocator, try self.internLexeme(parameter.lexeme));
            if (!self.match(&.{.comma})) break;
        }
    }
    _ = try self.consume(.rparen, &.{.rparen});

    return .{
        .name = name,
        .parameters = try parameters.toOwnedSlice(self.allocator),
        .body = try self.block(),
    };
}

fn varDeclaration(self: *Parser) Error!ast.Stmt {
    const name_tok = try self.consume(.identifier, &.{.identifier});
    const name = try self.internLexeme(name_tok.lexeme);

    var initializer: ?*const ast.Expr = null;
    if (self.match(&.{.equal})) initializer = try self.expression();
    _ = try self.consume(.semicolon, &.{.semicolon});

    return .{ .var_decl = .{
        .name = name,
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
    const callee = try self.newExpr(.{ .variable = Symbols.wellKnown(.print) });
    const arguments = try self.allocator.alloc(*const ast.Expr, 1);
    arguments[0] = value;
    const call_expr = try self.newExpr(.{ .call = .{
        .callee = callee,
        .arguments = arguments,
    } });
    return .{ .expression = call_expr };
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
    if (self.allow_trailing_expr and self.isAtEnd()) {
        return .{ .expression = expr };
    }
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
            const name = try self.consumeMemberName();
            expr = try self.newExpr(.{
                .get = .{ .object = expr, .name = try self.internLexeme(name.lexeme) },
            });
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
    if (self.match(&.{.integer})) {
        const token = self.previous();
        const digits = token.lexeme[0 .. token.lexeme.len - 1];
        const value = std.fmt.parseInt(i64, digits, 10) catch {
            self.diagnostic = .{
                .position = .{ .line = token.line, .column = token.column },
                .item = .{ .integer_overflow = token },
            };
            return error.ParseError;
        };
        return self.newExpr(.{ .literal = .{ .integer = value } });
    }
    if (self.match(&.{.string})) {
        const token = self.previous();
        return self.newExpr(.{ .literal = .{
            .string = token.lexeme[1 .. token.lexeme.len - 1],
        } });
    }
    if (self.match(&.{.symbol})) {
        const token = self.previous();
        const raw = token.lexeme[1..];
        const spelling = if (raw.len >= 2 and raw[0] == '"')
            raw[1 .. raw.len - 1]
        else
            raw;
        return self.newExpr(.{ .literal = .{ .symbol = try self.internLexeme(spelling) } });
    }
    if (self.match(&.{.identifier})) {
        return self.newExpr(.{ .variable = try self.internLexeme(self.previous().lexeme) });
    }
    if (self.match(&.{.this})) {
        return self.newExpr(.this);
    }
    if (self.match(&.{.super})) {
        _ = try self.consume(.dot, &.{.dot});
        const method = try self.consumeMemberName();
        return self.newExpr(.{ .super = try self.internLexeme(method.lexeme) });
    }
    if (self.match(&.{.lparen})) {
        const expr = try self.expression();
        _ = try self.consume(.rparen, &.{.rparen});
        return self.newExpr(.{ .grouping = expr });
    }

    return self.failUnexpected(&.{
        .false,  .true,    .nil,    .this,       .super,
        .number, .integer, .string, .symbol, .identifier, .lparen,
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

fn consumeMemberName(self: *Parser) Error!Token {
    if (self.check(.identifier) or self.check(.print)) return self.advance();
    return self.failUnexpected(&.{.identifier});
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
