//! Abstract syntax tree for the Lox programming language.
//!
//! Nodes borrow identifier and string lexemes from the tokenizer source. They
//! are allocated by the parser's allocator; callers typically use an arena.

/// A Lox expression.
pub const Expr = union(enum) {
    literal: Literal,
    grouping: *const Expr,
    unary: Unary,
    binary: Binary,
    logical: Logical,
    variable: []const u8,
    assign: Assign,
    call: Call,
    get: Get,
    set: Set,
    this,
    super: []const u8,
};

pub const Literal = union(enum) {
    number: f64,
    /// Unescaped contents of a string literal, without the quotes.
    string: []const u8,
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
    name: []const u8,
    value: *const Expr,
};

pub const Call = struct {
    callee: *const Expr,
    arguments: []const *const Expr,
};

pub const Get = struct {
    object: *const Expr,
    name: []const u8,
};

pub const Set = struct {
    object: *const Expr,
    name: []const u8,
    value: *const Expr,
};

/// A statement or declaration.
pub const Stmt = union(enum) {
    expression: *const Expr,
    print: *const Expr,
    var_decl: VarDecl,
    block: []const Stmt,
    if_stmt: If,
    while_stmt: While,
    function: Function,
    return_stmt: ?*const Expr,
    class: Class,
};

pub const VarDecl = struct {
    name: []const u8,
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
    name: []const u8,
    parameters: []const []const u8,
    body: []const Stmt,
};

pub const Class = struct {
    name: []const u8,
    /// The superclass as a variable expression, if one was declared.
    superclass: ?*const Expr,
    methods: []const Function,
};
