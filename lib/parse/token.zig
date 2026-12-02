//! Zero-copy lexical tokens for the Lox programming language.

/// A token produced by the tokenizer.
///
/// `lexeme` always points into the tokenizer's source buffer. String lexemes
/// include their surrounding quotes.
pub const Token = struct {
    tag: Tag,
    lexeme: []const u8,
    /// One-based position of the first character.
    line: usize,
    column: usize,

    pub const Tag = enum {
        // Single-character tokens.
        lparen,
        rparen,
        lbrace,
        rbrace,
        comma,
        dot,
        minus,
        plus,
        semicolon,
        slash,
        star,

        // One- or two-character tokens.
        bang,
        bang_equal,
        equal,
        equal_equal,
        greater,
        greater_equal,
        less,
        less_equal,

        // Literals.
        identifier,
        string,
        number,
        integer,
        symbol,

        // Keywords.
        @"and",
        class,
        @"else",
        false,
        @"for",
        fun,
        @"if",
        nil,
        @"or",
        print,
        @"return",
        super,
        this,
        true,
        @"var",
        @"while",

        eof,
    };
};
