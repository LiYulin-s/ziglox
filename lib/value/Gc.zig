//! Collector interface for GC-managed heap objects (`GcObject`). The caller
//! establishes safepoints; allocation and string interning do not establish one
//! implicitly. `copy()` shallow-clones a heap object's payload.

const GcObject = @import("gc_object.zig").GcObject;
const std = @import("std");
const Gc = @This();

pub const StringPool = @import("StringPool.zig");
pub const Error = std.mem.Allocator.Error;

ctx: *anyopaque,
vtable: *const VTable,
/// Permanent, collector-owned root. Each `ref(root, target)` keeps `target` alive
/// until its matching `deref(root, target)`. Tracing backends enumerate these edges.
root: *GcObject,

pub const Guard = struct {
    ctx: *anyopaque,
    release: *const fn (ctx: *anyopaque) void,

    pub fn deinit(self: Guard) void {
        self.release(self.ctx);
    }
};

pub const VTable = struct {
    /// Allocates an `.object` heap object with `size` bytes aligned to `alignment`.
    /// Returns one caller-owned reference under RC (release via `deref(null, obj)`).
    alloc: *const fn (ctx: *anyopaque, size: usize, alignment: std.mem.Alignment) Error!*GcObject,
    /// Registers a reference to `target`.
    /// - `owner != null`: adds one edge `owner -> target` (multiset) and retains `target`.
    /// - `owner == null`: acquires one caller-owned temporary reference (no-op under Tracing).
    ref: *const fn (ctx: *anyopaque, owner: ?*GcObject, target: *GcObject) Error!void,
    /// Releases a reference to `target`.
    /// - `owner != null`: removes one edge `owner -> target`.
    /// - `owner == null`: drops one caller-owned temporary reference (no-op under Tracing).
    /// An RC backend reclaims `target` (and cascades to its children) immediately on its last release.
    deref: *const fn (ctx: *anyopaque, owner: ?*GcObject, target: *GcObject) void,
    safepoint: *const fn (ctx: *anyopaque) Error!Guard,
    /// Shallow-copies `src`'s kind, alignment, and payload bytes into a fresh heap object.
    /// Does not copy outgoing `ref` edges and does not intern strings into `StringPool`.
    /// Returns one caller-owned reference under RC.
    copy: *const fn (ctx: *anyopaque, src: *GcObject) Error!*GcObject,
    collect: *const fn (ctx: *anyopaque) Error!void,

    /// Non-allocating lookup. The result is borrowed, not rooted or retained.
    lookupString: *const fn (ctx: *anyopaque, bytes: []const u8) ?*GcObject,
    /// Returns the canonical live string in this collector, copying the input on a miss.
    /// Like `alloc`, returns one caller-owned reference under RC, including on a hit.
    /// The pool holds no strong reference; evict before reclaiming the string or its bytes.
    internString: *const fn (ctx: *anyopaque, bytes: []const u8) Error!*GcObject,
};

pub fn alloc(self: Gc, size: usize, alignment: std.mem.Alignment) Error!*GcObject {
    return self.vtable.alloc(self.ctx, size, alignment);
}

pub fn create(self: Gc, comptime T: type) Error!*GcObject {
    return self.alloc(@sizeOf(T), .of(T));
}

pub fn ref(self: Gc, owner: ?*GcObject, target: *GcObject) Error!void {
    std.debug.assert(target.head.kind != .root);
    return self.vtable.ref(self.ctx, owner, target);
}

pub fn deref(self: Gc, owner: ?*GcObject, target: *GcObject) void {
    std.debug.assert(target.head.kind != .root);
    self.vtable.deref(self.ctx, owner, target);
}

pub fn safepoint(self: Gc) Error!Guard {
    return self.vtable.safepoint(self.ctx);
}

pub fn copy(self: Gc, src: *GcObject) Error!*GcObject {
    std.debug.assert(src.head.kind != .root);
    return self.vtable.copy(self.ctx, src);
}

pub fn collect(self: Gc) Error!void {
    return self.vtable.collect(self.ctx);
}

pub fn lookupString(self: Gc, bytes: []const u8) ?*GcObject {
    return self.vtable.lookupString(self.ctx, bytes);
}

pub fn internString(self: Gc, bytes: []const u8) Error!*GcObject {
    return self.vtable.internString(self.ctx, bytes);
}

test "root references keep an interned string alive across an explicit safepoint" {
    const Collector = struct {
        pool: StringPool = .{},
        object: GcObject = undefined,
        bytes: [1]u8 = undefined,
        references: usize = 0,
        in_safepoint: bool = false,

        fn from(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }

        fn lookup(ctx: *anyopaque, bytes: []const u8) ?*GcObject {
            return from(ctx).pool.lookup(bytes);
        }

        fn intern(ctx: *anyopaque, bytes: []const u8) Error!*GcObject {
            const self = from(ctx);
            if (self.pool.lookup(bytes)) |obj| {
                self.references += 1;
                return obj;
            }
            if (self.references != 0 or bytes.len > self.bytes.len) return error.OutOfMemory;
            @memcpy(self.bytes[0..bytes.len], bytes);
            self.object = GcObject.init(.string, @intCast(bytes.len), .@"1", if (bytes.len == 0) null else &self.bytes);
            const obj = try self.pool.intern(std.testing.allocator, &self.object);
            self.references = 1;
            return obj;
        }

        fn retain(ctx: *anyopaque, _: ?*GcObject, target: *GcObject) Error!void {
            const self = from(ctx);
            std.debug.assert(target == &self.object);
            self.references += 1;
        }

        fn drop(ctx: *anyopaque, _: ?*GcObject, target: *GcObject) void {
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
    var root = GcObject.init(.root, 0, .@"1", null);
    const gc: Gc = .{ .ctx = &collector, .vtable = &table, .root = &root };

    var input = "x".*;
    const obj = try gc.internString(&input);
    input[0] = 'y';
    try std.testing.expectEqualStrings("x", obj.stringBytes());
    const same = try gc.internString("x");
    try std.testing.expect(same == obj);
    try std.testing.expect(gc.lookupString(&input) == null);
    try std.testing.expect(!collector.in_safepoint);

    try gc.ref(gc.root, obj);
    try gc.ref(gc.root, obj);
    gc.deref(null, obj);
    gc.deref(null, same);
    {
        const guard = try gc.safepoint();
        defer guard.deinit();
        try std.testing.expect(gc.lookupString("x") == obj);
    }
    try std.testing.expect(!collector.in_safepoint);
    gc.deref(gc.root, obj);
    try std.testing.expect(gc.lookupString("x") == obj);
    gc.deref(gc.root, obj);
    try std.testing.expect(gc.lookupString("x") == null);
}
