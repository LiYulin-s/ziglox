//! Collector interface for runtime values. The caller establishes safepoints;
//! allocation and string interning do not establish one implicitly.
//! Simple values are copied by assignment; copy() shallow-clones a heap value's payload.

const Value = @import("Value.zig");
const std = @import("std");
const Gc = @This();

pub const StringPool = @import("StringPool.zig");
pub const Error = std.mem.Allocator.Error;

ctx: *anyopaque,
vtable: *const VTable,
/// Permanent, collector-owned root. Each `ref(root, target)` keeps `target` alive
/// until its matching `deref(root, target)`. Tracing backends enumerate these edges.
root: *Value,

pub const Guard = struct {
    ctx: *anyopaque,
    release: *const fn (ctx: *anyopaque) void,

    pub fn deinit(self: Guard) void {
        self.release(self.ctx);
    }
};

pub const VTable = struct {
    /// Allocates an `.object` heap value with `size` bytes aligned to `alignment`.
    /// Returns one caller-owned reference under RC (release via `deref(null, value)`).
    alloc: *const fn (ctx: *anyopaque, size: usize, alignment: std.mem.Alignment) Error!*Value,
    /// Registers a reference to `target`.
    /// - `owner != null`: adds one edge `owner -> target` (multiset) and retains `target`.
    /// - `owner == null`: acquires one caller-owned temporary reference (no-op under Tracing).
    ref: *const fn (ctx: *anyopaque, owner: ?*Value, target: *Value) Error!void,
    /// Releases a reference to `target`.
    /// - `owner != null`: removes one edge `owner -> target`.
    /// - `owner == null`: drops one caller-owned temporary reference (no-op under Tracing).
    /// An RC backend reclaims `target` (and cascades to its children) immediately on its last release.
    deref: *const fn (ctx: *anyopaque, owner: ?*Value, target: *Value) void,
    safepoint: *const fn (ctx: *anyopaque) Error!Guard,
    /// Shallow-copies `src`'s kind, alignment, and payload bytes into a fresh heap value.
    /// Does not copy outgoing `ref` edges and does not intern strings into `StringPool`.
    /// Returns one caller-owned reference under RC.
    copy: *const fn (ctx: *anyopaque, src: *Value) Error!*Value,
    collect: *const fn (ctx: *anyopaque) Error!void,

    /// Non-allocating lookup. The result is borrowed, not rooted or retained.
    lookupString: *const fn (ctx: *anyopaque, bytes: []const u8) ?*Value,
    /// Returns the canonical live string in this collector, copying the input on a miss.
    /// Like `alloc`, returns one caller-owned reference under RC, including on a hit.
    /// The pool holds no strong reference; evict before reclaiming the string or its bytes.
    internString: *const fn (ctx: *anyopaque, bytes: []const u8) Error!*Value,
};

pub fn alloc(self: Gc, size: usize, alignment: std.mem.Alignment) Error!*Value {
    return self.vtable.alloc(self.ctx, size, alignment);
}

pub fn create(self: Gc, comptime T: type) Error!*Value {
    return self.alloc(@sizeOf(T), .of(T));
}

pub fn ref(self: Gc, owner: ?*Value, target: *Value) Error!void {
    if (target.isSimple()) return;
    std.debug.assert(target.head.kind != .root);
    if (owner) |o| std.debug.assert(!o.isSimple());
    return self.vtable.ref(self.ctx, owner, target);
}

pub fn deref(self: Gc, owner: ?*Value, target: *Value) void {
    if (target.isSimple()) return;
    std.debug.assert(target.head.kind != .root);
    if (owner) |o| std.debug.assert(!o.isSimple());
    self.vtable.deref(self.ctx, owner, target);
}

pub fn safepoint(self: Gc) Error!Guard {
    return self.vtable.safepoint(self.ctx);
}

pub fn copy(self: Gc, src: *Value) Error!*Value {
    std.debug.assert(!src.isSimple());
    std.debug.assert(src.head.kind != .root);
    return self.vtable.copy(self.ctx, src);
}

pub fn collect(self: Gc) Error!void {
    return self.vtable.collect(self.ctx);
}

pub fn lookupString(self: Gc, bytes: []const u8) ?*Value {
    return self.vtable.lookupString(self.ctx, bytes);
}

pub fn internString(self: Gc, bytes: []const u8) Error!*Value {
    return self.vtable.internString(self.ctx, bytes);
}

test "root references keep an interned string alive across an explicit safepoint" {
    const Collector = struct {
        pool: StringPool = .{},
        value: Value = undefined,
        bytes: [1]u8 = undefined,
        references: usize = 0,
        in_safepoint: bool = false,

        fn from(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }

        fn lookup(ctx: *anyopaque, bytes: []const u8) ?*Value {
            return from(ctx).pool.lookup(bytes);
        }

        fn intern(ctx: *anyopaque, bytes: []const u8) Error!*Value {
            const self = from(ctx);
            if (self.pool.lookup(bytes)) |value| {
                self.references += 1;
                return value;
            }
            if (self.references != 0 or bytes.len > self.bytes.len) return error.OutOfMemory;
            @memcpy(self.bytes[0..bytes.len], bytes);
            self.value = Value.initHeap(.string, @intCast(bytes.len), .@"1", if (bytes.len == 0) null else &self.bytes);
            const value = try self.pool.intern(std.testing.allocator, &self.value);
            self.references = 1;
            return value;
        }

        fn retain(ctx: *anyopaque, _: ?*Value, target: *Value) Error!void {
            const self = from(ctx);
            std.debug.assert(target == &self.value);
            self.references += 1;
        }

        fn drop(ctx: *anyopaque, _: ?*Value, target: *Value) void {
            const self = from(ctx);
            self.references -= 1;
            if (self.references == 0) self.pool.remove(target);
        }

        fn enter(ctx: *anyopaque) Error!Guard {
            std.debug.assert(!from(ctx).in_safepoint);
            from(ctx).in_safepoint = true;
            return .{ .ctx = ctx, .release = leave };
        }

        fn leave(ctx: *anyopaque) void {
            from(ctx).in_safepoint = false;
        }
    };

    const table: VTable = .{
        .alloc = undefined,
        .ref = Collector.retain,
        .deref = Collector.drop,
        .safepoint = Collector.enter,
        .copy = undefined,
        .collect = undefined,
        .lookupString = Collector.lookup,
        .internString = Collector.intern,
    };
    var collector: Collector = .{};
    defer collector.pool.deinit(std.testing.allocator);
    var root = Value.initHeap(.root, 0, .@"1", null);
    const gc: Gc = .{ .ctx = &collector, .vtable = &table, .root = &root };

    var immediate = Value.number(1);
    try gc.ref(gc.root, &immediate);
    gc.deref(gc.root, &immediate);
    try std.testing.expectEqual(@as(usize, 0), collector.references);

    var input = "x".*;
    const value = try gc.internString(&input);
    input[0] = 'y';
    try std.testing.expectEqualStrings("x", value.stringBytes());
    const same = try gc.internString("x");
    try std.testing.expect(same == value);
    try std.testing.expect(gc.lookupString(&input) == null);
    try std.testing.expect(!collector.in_safepoint);

    try gc.ref(gc.root, value);
    try gc.ref(gc.root, value);
    gc.deref(null, value);
    gc.deref(null, same);
    {
        const guard = try gc.safepoint();
        defer guard.deinit();
        try std.testing.expect(gc.lookupString("x") == value);
    }
    try std.testing.expect(!collector.in_safepoint);
    gc.deref(gc.root, value);
    try std.testing.expect(gc.lookupString("x") == value);
    gc.deref(gc.root, value);
    try std.testing.expect(gc.lookupString("x") == null);
}
