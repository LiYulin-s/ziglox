//! Unified symbol interning and reflection table for `ziglox`.
//!
//! Maps identifier and selector spellings to dense `u32` `Symbol` IDs.
//! Across the AST, bytecode compiler, and VM runtime, identifiers and selectors
//! travel strictly as `Symbol` values; string spellings exist solely inside this
//! table for parsing/interning and runtime symbol reflection (`:sym.toString()`,
//! `print`, diagnostics).

const std = @import("std");

pub const Symbol = @import("bytecode.zig").Symbol;
const Symbols = @This();

/// Spelling prefix for the implicit getter that `expr.name` sends.
pub const getter_prefix = ".";
/// Spelling prefix for the implicit setter that `expr.name = value` sends.
pub const setter_prefix = "=";

pub const Prefix = enum {
    none,
    getter,
    setter,

    pub fn bytes(self: Prefix) []const u8 {
        return switch (self) {
            .none => "",
            .getter => getter_prefix,
            .setter => setter_prefix,
        };
    }
};

/// Operators with fixed IDs `0..operator_count`, in declaration order.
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

pub const operator_count: u32 = @intCast(builtin_spellings.len);

/// Well-known language, dispatch, stdlib, and core-class symbols with fixed IDs
/// immediately following `Builtin` operators.
pub const WellKnown = enum(Symbol) {
    script = operator_count,
    this,
    super,
    call,
    init,
    method_missing,
    to_string,
    to_number,
    mod,
    floor,
    print,
    show,
    clock,
    import,
    eval,
    instance_eval,
    class_eval,
    system,
    object,
    nil,
    boolean,
    numeric,
    number,
    integer,
    symbol,
    string,
    class,
    closure,
    bound_method,
    native_method,
    module,
};

const well_known_spellings = [_][]const u8{
    "<script>",
    "this",
    "super",
    "call",
    "init",
    "method_missing",
    "toString",
    "toNumber",
    "mod",
    "floor",
    "print",
    "show",
    "clock",
    "import",
    "eval",
    "instance_eval",
    "class_eval",
    "System",
    "Object",
    "Nil",
    "Boolean",
    "Numeric",
    "Number",
    "Integer",
    "Symbol",
    "String",
    "Class",
    "Closure",
    "BoundMethod",
    "NativeMethod",
    "Module",
};

pub const reserved_count: u32 = operator_count + @as(u32, @intCast(well_known_spellings.len));

comptime {
    std.debug.assert(builtin_spellings.len == @typeInfo(Builtin).@"enum".field_names.len);
    std.debug.assert(well_known_spellings.len == @typeInfo(WellKnown).@"enum".field_names.len);
}

/// Pre-decoded per-unit selector entry mapping `Symbol` IDs to target VM `Symbol` IDs.
pub const SelectorKind = enum(u8) { plain, getter, setter };

pub const ResolvedSymbol = struct {
    kind: SelectorKind,
    /// Target `Symbol` ID for the full spelling (for globals and plain selectors).
    id: Symbol,
    /// Target `Symbol` ID with leading `.` or `=` stripped (for field/method lookup).
    bare_id: Symbol,
};

const PrefixedKey = struct {
    prefix: []const u8,
    base: []const u8,
};

const PrefixedAdapter = struct {
    pub fn eql(_: @This(), a: PrefixedKey, b: []const u8) bool {
        return b.len == a.prefix.len + a.base.len and
            std.mem.startsWith(u8, b, a.prefix) and
            std.mem.endsWith(u8, b, a.base);
    }

    pub fn hash(_: @This(), a: PrefixedKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(a.prefix);
        h.update(a.base);
        return h.final();
    }
};

/// Every spelling in ID order (`0..reserved_count` are static literals; `reserved_count..` are owned).
spellings: std.ArrayList([]const u8) = .empty,
by_spelling: std.StringHashMapUnmanaged(Symbol) = .empty,
owned_bytes: std.ArrayList([]u8) = .empty,
/// Lazily synchronized self-resolved selector entries shared by same-pool `Unit`s.
resolved: std.ArrayList(ResolvedSymbol) = .empty,

/// Returns a pool preloaded with every fixed-ID operator and well-known symbol.
pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Symbols {
    var self: Symbols = .{};
    errdefer self.deinit(gpa);

    try self.spellings.ensureTotalCapacity(gpa, reserved_count);
    try self.by_spelling.ensureTotalCapacity(gpa, reserved_count);

    for (builtin_spellings, 0..) |bytes, id| {
        self.spellings.appendAssumeCapacity(bytes);
        self.by_spelling.putAssumeCapacity(bytes, @intCast(id));
    }
    for (well_known_spellings, 0..) |bytes, idx| {
        const id: Symbol = operator_count + @as(Symbol, @intCast(idx));
        self.spellings.appendAssumeCapacity(bytes);
        self.by_spelling.putAssumeCapacity(bytes, id);
    }
    return self;
}

pub fn deinit(self: *Symbols, gpa: std.mem.Allocator) void {
    self.spellings.deinit(gpa);
    self.by_spelling.deinit(gpa);
    for (self.owned_bytes.items) |buf| gpa.free(buf);
    self.owned_bytes.deinit(gpa);
    self.resolved.deinit(gpa);
}

pub inline fn op(b: Builtin) Symbol {
    return @backingInt(b);
}

pub inline fn wellKnown(w: WellKnown) Symbol {
    return @backingInt(w);
}

/// The reflection spelling behind a fixed-ID operator.
pub fn builtinSpelling(b: Builtin) []const u8 {
    return builtin_spellings[@backingInt(b)];
}

/// The reflection spelling registered for `symbol`.
pub fn spelling(self: *const Symbols, symbol: Symbol) []const u8 {
    return self.spellings.items[symbol];
}

/// Total number of interned symbols, including fixed operators and well-known symbols.
pub fn count(self: *const Symbols) usize {
    return self.spellings.items.len;
}

/// Looks up the symbol for `bytes`, if already interned.
pub fn lookup(self: *const Symbols, bytes: []const u8) ?Symbol {
    return self.by_spelling.get(bytes);
}

/// Interns `bytes` (copying on miss so `Symbols` owns dynamic spellings).
pub fn intern(self: *Symbols, gpa: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!Symbol {
    if (self.by_spelling.get(bytes)) |existing| return existing;

    const owned = try gpa.dupe(u8, bytes);
    errdefer gpa.free(owned);
    try self.owned_bytes.append(gpa, owned);
    errdefer _ = self.owned_bytes.pop();

    const id: Symbol = @intCast(self.spellings.items.len);
    try self.spellings.append(gpa, owned);
    errdefer _ = self.spellings.pop();

    try self.by_spelling.put(gpa, owned, id);
    return id;
}

/// Zero-allocation lookup of `prefix ++ spelling(base)`.
pub fn lookupPrefixed(self: *const Symbols, prefix: Prefix, base: Symbol) ?Symbol {
    const p = prefix.bytes();
    if (p.len == 0) return base;
    return self.by_spelling.getAdapted(
        PrefixedKey{ .prefix = p, .base = self.spelling(base) },
        PrefixedAdapter{},
    );
}

/// Interns `prefix ++ spelling(base)` without intermediate allocation on cache hits or <=256B names.
pub fn internPrefixed(
    self: *Symbols,
    gpa: std.mem.Allocator,
    prefix: Prefix,
    base: Symbol,
) std.mem.Allocator.Error!Symbol {
    const p = prefix.bytes();
    if (p.len == 0) return base;
    if (self.lookupPrefixed(prefix, base)) |existing| return existing;

    const base_spelling = self.spelling(base);
    const total = p.len + base_spelling.len;
    var stack_buf: [256]u8 = undefined;
    if (total <= stack_buf.len) {
        @memcpy(stack_buf[0..p.len], p);
        @memcpy(stack_buf[p.len..total], base_spelling);
        return self.intern(gpa, stack_buf[0..total]);
    }
    const heap_buf = try gpa.alloc(u8, total);
    defer gpa.free(heap_buf);
    @memcpy(heap_buf[0..p.len], p);
    @memcpy(heap_buf[p.len..total], base_spelling);
    return self.intern(gpa, heap_buf);
}

/// Synchronizes `self.resolved` up to `self.count()` so same-pool `Unit`s can
/// share pre-decoded selector metadata without duplicating an O(|symbols|) map per unit.
pub fn syncResolved(self: *Symbols, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
    var i = self.resolved.items.len;
    while (i < self.spellings.items.len) : (i += 1) {
        const s: Symbol = @intCast(i);
        const entry: ResolvedSymbol = if (s < reserved_count)
            .{ .kind = .plain, .id = s, .bare_id = s }
        else blk: {
            const sp = self.spellings.items[i];
            if (sp.len > 0 and sp[0] == getter_prefix[0]) {
                const bare_id = try self.intern(gpa, sp[1..]);
                break :blk .{ .kind = .getter, .id = s, .bare_id = bare_id };
            } else if (sp.len > 0 and sp[0] == setter_prefix[0]) {
                const bare_id = try self.intern(gpa, sp[1..]);
                break :blk .{ .kind = .setter, .id = s, .bare_id = bare_id };
            } else {
                break :blk .{ .kind = .plain, .id = s, .bare_id = s };
            }
        };
        try self.resolved.append(gpa, entry);
    }
}

/// Pre-decodes and maps `source_pool` `Symbol` IDs into `self`'s `ResolvedSymbol` entries.
/// `pool_gpa` owns newly interned symbol strings inside `self`; `out_alloc` owns the returned slice.
pub fn resolvePool(
    self: *Symbols,
    pool_gpa: std.mem.Allocator,
    out_alloc: std.mem.Allocator,
    source_pool: *const Symbols,
) std.mem.Allocator.Error![]ResolvedSymbol {
    const sym_count = source_pool.count();
    const sym_map = try out_alloc.alloc(ResolvedSymbol, sym_count);
    errdefer out_alloc.free(sym_map);

    const same_pool = (self == source_pool);

    for (0..sym_count) |i| {
        const s: Symbol = @intCast(i);
        if (s < reserved_count) {
            sym_map[i] = .{ .kind = .plain, .id = s, .bare_id = s };
            continue;
        }
        const sp = source_pool.spelling(s);
        if (sp.len > 0 and sp[0] == getter_prefix[0]) {
            const bare_id = try self.intern(pool_gpa, sp[1..]);
            const full_id = if (same_pool) s else try self.intern(pool_gpa, sp);
            sym_map[i] = .{ .kind = .getter, .id = full_id, .bare_id = bare_id };
        } else if (sp.len > 0 and sp[0] == setter_prefix[0]) {
            const bare_id = try self.intern(pool_gpa, sp[1..]);
            const full_id = if (same_pool) s else try self.intern(pool_gpa, sp);
            sym_map[i] = .{ .kind = .setter, .id = full_id, .bare_id = bare_id };
        } else {
            const id = if (same_pool) s else try self.intern(pool_gpa, sp);
            sym_map[i] = .{ .kind = .plain, .id = id, .bare_id = id };
        }
    }
    return sym_map;
}

const testing = std.testing;

test "fixed operators and well-known symbols intern at their documented IDs" {
    var pool = try Symbols.init(testing.allocator);
    defer pool.deinit(testing.allocator);

    try testing.expectEqual(@as(Symbol, 0), try pool.intern(testing.allocator, "+"));
    try testing.expectEqual(@as(Symbol, 2), try pool.intern(testing.allocator, "binary -"));
    try testing.expectEqual(@as(Symbol, 11), try pool.intern(testing.allocator, "!"));
    try testing.expectEqual(wellKnown(.call), try pool.intern(testing.allocator, "call"));
    try testing.expectEqual(wellKnown(.init), try pool.intern(testing.allocator, "init"));
    try testing.expectEqual(wellKnown(.method_missing), try pool.intern(testing.allocator, "method_missing"));
    try testing.expectEqual(wellKnown(.object), try pool.intern(testing.allocator, "Object"));
    try testing.expectEqual(@as(usize, reserved_count), pool.count());
}

test "interned spellings own dynamic copies and support zero-alloc prefixed lookups" {
    const alloc = testing.allocator;
    var pool = try Symbols.init(alloc);
    defer pool.deinit(alloc);

    var temp = "counter".*;
    const first = try pool.intern(alloc, &temp);
    temp[0] = 'X';
    try testing.expectEqual(@as(Symbol, reserved_count), first);
    try testing.expectEqualStrings("counter", pool.spelling(first));
    try testing.expectEqual(first, try pool.intern(alloc, "counter"));

    const getter = try pool.internPrefixed(alloc, .getter, first);
    const setter = try pool.internPrefixed(alloc, .setter, first);
    try testing.expect(getter != first and setter != first and getter != setter);
    try testing.expectEqualStrings(".counter", pool.spelling(getter));
    try testing.expectEqualStrings("=counter", pool.spelling(setter));
    try testing.expectEqual(getter, pool.lookupPrefixed(.getter, first).?);
    try testing.expectEqual(setter, pool.lookupPrefixed(.setter, first).?);

    const long_base: [300]u8 = @splat('z');
    const long_id = try pool.intern(alloc, &long_base);
    const long_get = try pool.internPrefixed(alloc, .getter, long_id);
    try testing.expectEqual(long_get, pool.lookupPrefixed(.getter, long_id).?);
}
