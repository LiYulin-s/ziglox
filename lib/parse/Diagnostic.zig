//! Diagnostics emitted by the tokenizer and parser.
const Token = @import("token.zig").Token;

/// A one-based line and column in the source.
pub const Position = struct {
    line: usize,
    column: usize,
};

pub const Item = union(enum) {
    unexpected_character: u8,
    unterminated_string,
    unexpected_token: struct {
        expected: []const Token.Tag,
        found: Token,
    },
    invalid_assignment_target,
    integer_overflow: Token,
};

/// The first error encountered while tokenizing or parsing.
const Diagnostic = @This();

position: Position,
item: Item,
