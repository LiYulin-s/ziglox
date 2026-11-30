//!
//! Compile-time pool mapping selector spellings to dense u32 IDs. Bytecode
//! operands carry the ID; spellings never exist at runtime.
//!
//! Symbols below have fixed ID
//! | Spelling | ID |
//! |----------|----|
//! | + | 0 |
//! | unary - | 1 |
//! | binary - | 2 |
//! | * | 3 |
//! | / | 4 |
//! | == | 5 |
//! | != | 6 |
//! | > | 7 |
//! | >= | 8 |
//! | < | 9 |
//! | <= | 10 |
//! | ! | 11 |
//!
//! The lexer can never produce a spelling starting with `.` or `=`, so the
//! compiler reserves those prefixes for synthesized selectors: the getter
//! `.name` behind `expr.name` and the setter `=name` behind `expr.name = v`.

const std = @import("std");

pub const Symbol = @import("bytecode.zig").Symbol;
const Symbols = @This();

/// Spelling prefix for the implicit getter that `expr.name` sends.
pub const getter_prefix = ".";
/// Spelling prefix for the implicit setter that `expr.name = value` sends.
pub const setter_prefix = "=";

/// Operators with fixed IDs, in declaration order.
pub const Builtin = enum(Symbol) {
    add,
    negate,
    subtract,
    multiply,
    divide,
    equal,
    not_equal,
    greater,
    greater_equal,
    less,
    less_equal,
    not,
};

const builtin_spellings = [_][]const u8{
    "+", "unary -", "binary -", "*", "/", "==", "!=", ">", ">=", "<", "<=", "!",
};

comptime {
    std.debug.assert(builtin_spellings.len == @typeInfo(Builtin).@"enum".field_names.len);
}

/// Every spelling in ID order. Entries borrow the caller's bytes.
spellings: std.ArrayList([]const u8) = .empty,
by_spelling: std.StringHashMapUnmanaged(Symbol) = .empty,

/// Returns a pool preloaded with every fixed-ID spelling.
pub fn init(allocator: std.mem.Allocator) std.mem.Allocator.Error!Symbols {
    var self: Symbols = .{};
    errdefer self.deinit(allocator);
    try self.spellings.ensureTotalCapacity(allocator, builtin_spellings.len);
    try self.by_spelling.ensureTotalCapacity(allocator, builtin_spellings.len);
    for (builtin_spellings, 0..) |bytes, id| {
        self.spellings.appendAssumeCapacity(bytes);
        self.by_spelling.putAssumeCapacity(bytes, @intCast(id));
    }
    return self;
}

pub fn deinit(self: *Symbols, allocator: std.mem.Allocator) void {
    self.spellings.deinit(allocator);
    self.by_spelling.deinit(allocator);
}

/// The spelling behind a fixed-ID operator.
pub fn builtinSpelling(builtin: Builtin) []const u8 {
    return builtin_spellings[@backingInt(builtin)];
}

/// The spelling registered for a symbol. `symbol` must come from `intern`.
pub fn spelling(self: *const Symbols, symbol: Symbol) []const u8 {
    return self.spellings.items[symbol];
}

/// The number of interned symbols, including the fixed builtins.
pub fn count(self: *const Symbols) usize {
    return self.spellings.items.len;
}

/// The symbol for a spelling, if it was already interned.
pub fn lookup(self: *const Symbols, bytes: []const u8) ?Symbol {
    return self.by_spelling.get(bytes);
}

/// Returns the canonical symbol for `bytes`, interning it on first use.
/// The bytes must outlive the pool; the pool never copies them.
pub fn intern(self: *Symbols, allocator: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!Symbol {
    const entry = try self.by_spelling.getOrPut(allocator, bytes);
    if (entry.found_existing) return entry.value_ptr.*;
    errdefer self.by_spelling.removeByPtr(entry.key_ptr);
    const id: Symbol = @intCast(self.spellings.items.len);
    try self.spellings.append(allocator, bytes);
    entry.value_ptr.* = id;
    return id;
}

/// Returns `prefix ++ name`, the selector spelling for a synthesized
/// getter/setter overload. The caller owns the result and must keep it alive
/// at least as long as the pool that interns it.
pub fn overloadSpelling(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) std.mem.Allocator.Error![]u8 {
    return std.mem.concat(allocator, u8, &.{ prefix, name });
}

test "fixed spellings intern at their documented IDs" {
    var pool = try Symbols.init(std.testing.allocator);
    defer pool.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(Symbol, 0), try pool.intern(std.testing.allocator, "+"));
    try std.testing.expectEqual(@as(Symbol, 2), try pool.intern(std.testing.allocator, "binary -"));
    try std.testing.expectEqual(@as(Symbol, 11), try pool.intern(std.testing.allocator, "!"));
    try std.testing.expectEqual(builtin_spellings.len, pool.count());
}

test "interned spellings deduplicate and stay retrievable" {
    var pool = try Symbols.init(std.testing.allocator);
    defer pool.deinit(std.testing.allocator);

    const first = try pool.intern(std.testing.allocator, "counter");
    try std.testing.expectEqual(@as(Symbol, builtin_spellings.len), first);
    try std.testing.expectEqual(first, try pool.intern(std.testing.allocator, "counter"));
    try std.testing.expectEqualStrings("counter", pool.spelling(first));
    try std.testing.expectEqual(first + 1, try pool.intern(std.testing.allocator, "other"));
    try std.testing.expectEqual(null, pool.lookup("missing"));
    try std.testing.expectEqual(first, pool.lookup("counter"));
}

test "getter and setter overload spellings stay distinct from the bare name" {
    const alloc = std.testing.allocator;
    var pool = try Symbols.init(alloc);
    defer pool.deinit(alloc);

    const get_x = try Symbols.overloadSpelling(alloc, Symbols.getter_prefix, "x");
    defer alloc.free(get_x);
    const set_x = try Symbols.overloadSpelling(alloc, Symbols.setter_prefix, "x");
    defer alloc.free(set_x);

    const bare = try pool.intern(alloc, "x");
    const getter = try pool.intern(alloc, get_x);
    const setter = try pool.intern(alloc, set_x);
    try std.testing.expect(getter != bare);
    try std.testing.expect(setter != bare);
    try std.testing.expect(getter != setter);
    try std.testing.expectEqualStrings(".x", pool.spelling(getter));
    try std.testing.expectEqualStrings("=x", pool.spelling(setter));
}
