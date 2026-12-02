//! Zero-copy tokenizer for the Lox programming language.
//!
//! The source is wrapped in an `Io.Reader`, so lookahead and consumption use
//! `peekByte`/`takeByte` instead of manual index bookkeeping. Lexemes are
//! sliced out of the original source; the reader only tracks the cursor.

const std = @import("std");
const Io = std.Io;

const Tokenizer = @This();
const Diagnostic = @import("Diagnostic.zig");
const Token = @import("token.zig").Token;

source: []const u8,
reader: Io.Reader,
/// One-based position of the next character.
line: usize = 1,
column: usize = 1,
diagnostic: ?Diagnostic = null,

pub const Error = error{
    UnexpectedCharacter,
    UnterminatedString,
};

pub fn init(source: []const u8) Tokenizer {
    return .{
        .source = source,
        .reader = .fixed(source),
    };
}

/// Returns the next token, including `.eof` once the source is exhausted.
/// After an error no further calls are meaningful.
pub fn next(self: *Tokenizer) Error!Token {
    self.diagnostic = null;
    self.skipTrivia();

    const start = self.reader.seek;
    const line = self.line;
    const column = self.column;

    const byte = self.advance() orelse return self.make(.eof, start, line, column);

    switch (byte) {
        '(' => return self.make(.lparen, start, line, column),
        ')' => return self.make(.rparen, start, line, column),
        '{' => return self.make(.lbrace, start, line, column),
        '}' => return self.make(.rbrace, start, line, column),
        ',' => return self.make(.comma, start, line, column),
        '.' => return self.make(.dot, start, line, column),
        '-' => return self.make(.minus, start, line, column),
        '+' => return self.make(.plus, start, line, column),
        ';' => return self.make(.semicolon, start, line, column),
        '/' => return self.make(.slash, start, line, column),
        '*' => return self.make(.star, start, line, column),
        '!' => return self.make(if (self.match('=')) .bang_equal else .bang, start, line, column),
        '=' => return self.make(if (self.match('=')) .equal_equal else .equal, start, line, column),
        '>' => return self.make(if (self.match('=')) .greater_equal else .greater, start, line, column),
        '<' => return self.make(if (self.match('=')) .less_equal else .less, start, line, column),
        '0'...'9' => return self.number(start, line, column),
        '"' => return self.string(start, line, column),
        ':' => return self.symbol(start, line, column),
        else => {
            if (isAlpha(byte)) return self.identifier(start, line, column);
            self.diagnostic = .{
                .position = .{ .line = line, .column = column },
                .item = .{ .unexpected_character = byte },
            };
            return error.UnexpectedCharacter;
        },
    }
}

/// Scans the whole source into a newly allocated token list ending in `.eof`.
pub fn tokenize(
    self: *Tokenizer,
    allocator: std.mem.Allocator,
) (Error || std.mem.Allocator.Error)![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(allocator);

    while (true) {
        const token = try self.next();
        try tokens.append(allocator, token);
        if (token.tag == .eof) break;
    }
    return tokens.toOwnedSlice(allocator);
}

fn make(self: *const Tokenizer, tag: Token.Tag, start: usize, line: usize, column: usize) Token {
    return .{
        .tag = tag,
        .lexeme = self.source[start..self.reader.seek],
        .line = line,
        .column = column,
    };
}

fn atEnd(self: *const Tokenizer) bool {
    return self.reader.seek >= self.reader.end;
}

fn peekByte(self: *Tokenizer) ?u8 {
    if (self.atEnd()) return null;
    return self.reader.peekByte() catch null;
}

fn peekNext(self: *Tokenizer) ?u8 {
    if (self.reader.seek + 1 >= self.reader.end) return null;
    const bytes = self.reader.peek(2) catch return null;
    return bytes[1];
}

fn advance(self: *Tokenizer) ?u8 {
    if (self.atEnd()) return null;
    const byte = self.reader.takeByte() catch return null;
    if (byte == '\n') {
        self.line += 1;
        self.column = 1;
    } else {
        self.column += 1;
    }
    return byte;
}

fn match(self: *Tokenizer, expected: u8) bool {
    if (self.peekByte() != expected) return false;
    _ = self.advance();
    return true;
}

fn skipTrivia(self: *Tokenizer) void {
    while (self.peekByte()) |byte| {
        switch (byte) {
            ' ', '\r', '\t', '\n' => _ = self.advance(),
            '/' => {
                if (self.peekNext() != '/') return;
                _ = self.advance();
                _ = self.advance();
                while (self.peekByte()) |comment_byte| {
                    if (comment_byte == '\n') break;
                    _ = self.advance();
                }
            },
            else => return,
        }
    }
}

fn identifier(self: *Tokenizer, start: usize, line: usize, column: usize) Token {
    while (self.peekByte()) |byte| {
        if (!isAlphanumeric(byte)) break;
        _ = self.advance();
    }
    const lexeme = self.source[start..self.reader.seek];
    return .{
        .tag = keywords.get(lexeme) orelse .identifier,
        .lexeme = lexeme,
        .line = line,
        .column = column,
    };
}

fn number(self: *Tokenizer, start: usize, line: usize, column: usize) Token {
    while (self.peekByte()) |byte| {
        if (!std.ascii.isDigit(byte)) break;
        _ = self.advance();
    }

    if (self.peekByte()) |byte| {
        if (byte == '.') {
            if (self.peekNext()) |next_byte| {
                if (std.ascii.isDigit(next_byte)) {
                    _ = self.advance();
                    while (self.peekByte()) |digit| {
                        if (!std.ascii.isDigit(digit)) break;
                        _ = self.advance();
                    }
                    return self.make(.number, start, line, column);
                }
            }
        } else if ((byte == 'i' or byte == 'I') and
            (self.peekNext() == null or !isAlphanumeric(self.peekNext().?)))
        {
            _ = self.advance();
            return self.make(.integer, start, line, column);
        }
    }
    return self.make(.number, start, line, column);
}

fn string(self: *Tokenizer, start: usize, line: usize, column: usize) Error!Token {
    while (true) {
        const byte = self.advance() orelse {
            self.diagnostic = .{
                .position = .{ .line = line, .column = column },
                .item = .unterminated_string,
            };
            return error.UnterminatedString;
        };
        if (byte == '"') return self.make(.string, start, line, column);
    }
}

fn symbol(self: *Tokenizer, start: usize, line: usize, column: usize) Error!Token {
    if (self.peekByte()) |next_byte| {
        if (next_byte == '"') {
            _ = self.advance();
            while (true) {
                const b = self.advance() orelse {
                    self.diagnostic = .{
                        .position = .{ .line = line, .column = column },
                        .item = .unterminated_string,
                    };
                    return error.UnterminatedString;
                };
                if (b == '"') return self.make(.symbol, start, line, column);
            }
        }
        if ((next_byte == '.' or next_byte == '=') and self.peekNext() != null and isAlpha(self.peekNext().?)) {
            _ = self.advance();
            while (self.peekByte()) |b| {
                if (!isAlphanumeric(b)) break;
                _ = self.advance();
            }
            return self.make(.symbol, start, line, column);
        }
        if (isAlpha(next_byte)) {
            while (self.peekByte()) |b| {
                if (!isAlphanumeric(b)) break;
                _ = self.advance();
            }
            return self.make(.symbol, start, line, column);
        }
    }
    self.diagnostic = .{
        .position = .{ .line = line, .column = column },
        .item = .{ .unexpected_character = ':' },
    };
    return error.UnexpectedCharacter;
}

fn isAlpha(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_';
}

fn isAlphanumeric(byte: u8) bool {
    return isAlpha(byte) or std.ascii.isDigit(byte);
}

const keywords = std.StaticStringMap(Token.Tag).initComptime(.{
    .{ "and", .@"and" },
    .{ "class", .class },
    .{ "else", .@"else" },
    .{ "false", .false },
    .{ "for", .@"for" },
    .{ "fun", .fun },
    .{ "if", .@"if" },
    .{ "nil", .nil },
    .{ "or", .@"or" },
    .{ "print", .print },
    .{ "return", .@"return" },
    .{ "super", .super },
    .{ "this", .this },
    .{ "true", .true },
    .{ "var", .@"var" },
    .{ "while", .@"while" },
});

test "scans punctuation" {
    var tokenizer: Tokenizer = .init("( ) { } , . - + ; / * ! != = == > >= < <=");
    const expected = [_]Token.Tag{
        .lparen,  .rparen,        .lbrace,     .rbrace,     .comma,
        .dot,     .minus,         .plus,       .semicolon,  .slash,
        .star,    .bang,          .bang_equal, .equal,      .equal_equal,
        .greater, .greater_equal, .less,       .less_equal, .eof,
    };
    for (expected) |tag| {
        try std.testing.expectEqual(tag, (try tokenizer.next()).tag);
    }
}

test "distinguishes keywords from identifiers" {
    var tokenizer: Tokenizer = .init("andy and classy class _x9 fun");
    const expected = [_]Token.Tag{
        .identifier, .@"and", .identifier, .class, .identifier, .fun, .eof,
    };
    for (expected) |tag| {
        try std.testing.expectEqual(tag, (try tokenizer.next()).tag);
    }
}

test "tracks one-based line and column" {
    var tokenizer: Tokenizer = .init("var x =\n  1;");
    const positions = [_]struct { line: usize, column: usize }{
        .{ .line = 1, .column = 1 },
        .{ .line = 1, .column = 5 },
        .{ .line = 1, .column = 7 },
        .{ .line = 2, .column = 3 },
        .{ .line = 2, .column = 4 },
        .{ .line = 2, .column = 5 },
    };
    for (positions) |position| {
        const token = try tokenizer.next();
        try std.testing.expectEqual(position.line, token.line);
        try std.testing.expectEqual(position.column, token.column);
    }
}

test "scans numbers without consuming a trailing dot" {
    var tokenizer: Tokenizer = .init("123 45.67 8.");
    const expected = [_]Token.Tag{ .number, .number, .number, .dot, .eof };
    for (expected) |tag| {
        try std.testing.expectEqual(tag, (try tokenizer.next()).tag);
    }
}

test "scans integer literals with i/I suffix without clobbering decimals or keywords" {
    var tokenizer: Tokenizer = .init("0i 42I 10i.mod(3i) 12.5i 7if");
    const expected = [_]struct { tag: Token.Tag, lexeme: []const u8 }{
        .{ .tag = .integer, .lexeme = "0i" },
        .{ .tag = .integer, .lexeme = "42I" },
        .{ .tag = .integer, .lexeme = "10i" },
        .{ .tag = .dot, .lexeme = "." },
        .{ .tag = .identifier, .lexeme = "mod" },
        .{ .tag = .lparen, .lexeme = "(" },
        .{ .tag = .integer, .lexeme = "3i" },
        .{ .tag = .rparen, .lexeme = ")" },
        .{ .tag = .number, .lexeme = "12.5" },
        .{ .tag = .identifier, .lexeme = "i" },
        .{ .tag = .number, .lexeme = "7" },
        .{ .tag = .@"if", .lexeme = "if" },
        .{ .tag = .eof, .lexeme = "" },
    };
    for (expected) |exp| {
        const tok = try tokenizer.next();
        try std.testing.expectEqual(exp.tag, tok.tag);
        try std.testing.expectEqualStrings(exp.lexeme, tok.lexeme);
    }
}

test "strings may span lines and comments are skipped" {
    var tokenizer: Tokenizer = .init("\"a\nb\" // comment\nvar");
    const string_token = try tokenizer.next();
    try std.testing.expectEqual(Token.Tag.string, string_token.tag);
    try std.testing.expectEqualStrings("\"a\nb\"", string_token.lexeme);
    try std.testing.expectEqual(@as(usize, 1), string_token.line);

    const var_token = try tokenizer.next();
    try std.testing.expectEqual(Token.Tag.@"var", var_token.tag);
    try std.testing.expectEqual(@as(usize, 3), var_token.line);
    try std.testing.expectEqual(@as(usize, 1), var_token.column);
}

test "reports unexpected characters" {
    var tokenizer: Tokenizer = .init("@");
    try std.testing.expectError(error.UnexpectedCharacter, tokenizer.next());
    const diagnostic = tokenizer.diagnostic.?;
    try std.testing.expectEqual(@as(usize, 1), diagnostic.position.line);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.position.column);
    try std.testing.expectEqual(@as(u8, '@'), diagnostic.item.unexpected_character);
}

test "reports unterminated strings" {
    var tokenizer: Tokenizer = .init("\"oops");
    try std.testing.expectError(error.UnterminatedString, tokenizer.next());
    const diagnostic = tokenizer.diagnostic.?;
    try std.testing.expectEqual(
        std.meta.Tag(Diagnostic.Item).unterminated_string,
        std.meta.activeTag(diagnostic.item),
    );
}

test "scans symbol literals and rejects bare colon" {
    var tokenizer: Tokenizer = .init(":add :.x :=x :\"+\" :\"unary -\"");
    const expected = [_][]const u8{ ":add", ":.x", ":=x", ":\"+\"", ":\"unary -\"" };
    for (expected) |lex| {
        const tok = try tokenizer.next();
        try std.testing.expectEqual(Token.Tag.symbol, tok.tag);
        try std.testing.expectEqualStrings(lex, tok.lexeme);
    }
    try std.testing.expectEqual(Token.Tag.eof, (try tokenizer.next()).tag);

    var bad: Tokenizer = .init(": 123");
    try std.testing.expectError(error.UnexpectedCharacter, bad.next());
    try std.testing.expectEqual(@as(u8, ':'), bad.diagnostic.?.item.unexpected_character);
}
