//! Abstract syntax tree for the Lox programming language.
//!
//! Identifiers, member selectors, parameter names, and `:symbol` literals are
//! interned as `Symbol` IDs during parsing. String literals borrow unescaped
//! slices from the tokenizer source; nodes are allocated in the parser's arena.

const Symbols = @import("../Symbols.zig");
pub const Symbol = Symbols.Symbol;

/// A Lox expression.
pub const Expr = union(enum) {
    literal: Literal,
    grouping: *const Expr,
    unary: Unary,
    binary: Binary,
    logical: Logical,
    variable: Symbol,
    assign: Assign,
    call: Call,
    get: Get,
    set: Set,
    this,
    super: Symbol,
};

pub const Literal = union(enum) {
    number: f64,
    integer: i64,
    /// Unescaped contents of a string literal, without the quotes.
    string: []const u8,
    /// Interned `Symbol` ID of a `:symbol` literal.
    symbol: Symbol,
    boolean: bool,
    nil,
};

pub const UnaryOp = enum {
    bang,
    minus,
};

pub const BinaryOp = enum {
    add,
    subtract,
    multiply,
    divide,
    equal,
    not_equal,
    greater,
    greater_equal,
    less,
    less_equal,
};

pub const LogicalOp = enum {
    @"and",
    @"or",
};

pub const Unary = struct {
    op: UnaryOp,
    operand: *const Expr,
};

pub const Binary = struct {
    left: *const Expr,
    op: BinaryOp,
    right: *const Expr,
};

pub const Logical = struct {
    left: *const Expr,
    op: LogicalOp,
    right: *const Expr,
};

pub const Assign = struct {
    name: Symbol,
    value: *const Expr,
};

pub const Call = struct {
    callee: *const Expr,
    arguments: []const *const Expr,
};

pub const Get = struct {
    object: *const Expr,
    name: Symbol,
};

pub const Set = struct {
    object: *const Expr,
    name: Symbol,
    value: *const Expr,
};

/// A statement or declaration.
pub const Stmt = union(enum) {
    expression: *const Expr,
    var_decl: VarDecl,
    block: []const Stmt,
    if_stmt: If,
    while_stmt: While,
    function: Function,
    return_stmt: ?*const Expr,
    class: Class,
};

pub const VarDecl = struct {
    name: Symbol,
    initializer: ?*const Expr,
};

pub const If = struct {
    condition: *const Expr,
    then_branch: *const Stmt,
    else_branch: ?*const Stmt,
};

pub const While = struct {
    condition: *const Expr,
    body: *const Stmt,
};

pub const Function = struct {
    name: Symbol,
    parameters: []const Symbol,
    body: []const Stmt,
};

pub const Class = struct {
    name: Symbol,
    /// The superclass as a variable expression, if one was declared.
    superclass: ?*const Expr,
    methods: []const Function,
};
