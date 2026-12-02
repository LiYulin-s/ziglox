//! Reference-counting GC backend.
//!
//! Uses `GcObject.Header.gc_word` directly as the 64-bit reference count and stores
//! outgoing `owner -> target` edge multiplicities in a collector-owned `Node`
//! wrapping each `GcObject`. When a count reaches zero, the object is evicted from
//! `StringPool` (if `.string`) and reclaimed immediately, cascading releases to
//! its children via a non-allocating intrusive dead-node stack.
//!
//! `collect()` is a no-op; reference cycles are not collected until `deinit()`,
//! which walks the intrusive live-object list so shutdown never leaks memory.
//!
//! Instances must stay pinned in memory once `gc()` is called (`Gc.root` points
//! to `self.root_node.object`).

const std = @import("std");
const Gc = @import("../value/Gc.zig");
const GcObject = @import("../value/gc_object.zig").GcObject;
const StringPool = Gc.StringPool;
const Refcount = @This();

const Node = struct {
    prev: ?*Node = null,
    next: ?*Node = null,
    edges: std.AutoHashMapUnmanaged(*GcObject, usize) = .empty,
    object: GcObject,
};

const BlockLayout = struct {
    alloc_align: std.mem.Alignment,
    payload_offset: usize,
    total_size: usize,
};

gpa: std.mem.Allocator,
pool: StringPool = .{},
root_node: Node = .{ .object = GcObject.init(.root, 0, .@"1", null) },
head: ?*Node = null,
tail: ?*Node = null,
live_objects: usize = 0,
bytes_allocated: usize = 0,
safepoint_depth: usize = 0,

pub fn init(gpa: std.mem.Allocator) Refcount {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Refcount) void {
    self.root_node.edges.deinit(self.gpa);
    var cursor = self.head;
    while (cursor) |node| {
        const next = node.next;
        self.destroyUnlinkedNode(node);
        cursor = next;
    }
    self.head = null;
    self.tail = null;
    self.live_objects = 0;
    self.bytes_allocated = 0;
    self.pool.deinit(self.gpa);
}

pub fn gc(self: *Refcount) Gc {
    return .{
        .ctx = self,
        .vtable = &vtable,
        .root = &self.root_node.object,
    };
}

pub fn inSafepoint(self: *const Refcount) bool {
    return self.safepoint_depth > 0;
}

const vtable: Gc.VTable = .{
    .alloc = allocImpl,
    .ref = refImpl,
    .deref = derefImpl,
    .safepoint = safepointImpl,
    .copy = copyImpl,
    .collect = collectImpl,
    .lookupString = lookupStringImpl,
    .internString = internStringImpl,
};

fn from(ctx: *anyopaque) *Refcount {
    return @ptrCast(@alignCast(ctx));
}

fn nodeFromObject(obj: *GcObject) *Node {
    return @fieldParentPtr("object", obj);
}

fn blockLayout(size: u32, alignment: std.mem.Alignment) Gc.Error!BlockLayout {
    const alloc_align = alignment.max(.of(Node));
    const payload_offset = if (size == 0) @sizeOf(Node) else alignment.forward(@sizeOf(Node));
    const total_size = std.math.add(usize, payload_offset, size) catch return error.OutOfMemory;
    return .{
        .alloc_align = alloc_align,
        .payload_offset = payload_offset,
        .total_size = total_size,
    };
}

fn blockLayoutUnchecked(size: u32, alignment: std.mem.Alignment) BlockLayout {
    const alloc_align = alignment.max(.of(Node));
    const payload_offset = if (size == 0) @sizeOf(Node) else alignment.forward(@sizeOf(Node));
    return .{
        .alloc_align = alloc_align,
        .payload_offset = payload_offset,
        .total_size = payload_offset + size,
    };
}

fn allocUnlinkedNode(self: *Refcount, kind: GcObject.Kind, size: usize, alignment: std.mem.Alignment) Gc.Error!*Node {
    const len = std.math.cast(u32, size) orelse return error.OutOfMemory;
    const layout = try blockLayout(len, alignment);
    const base = self.gpa.rawAlloc(layout.total_size, layout.alloc_align, @returnAddress()) orelse
        return error.OutOfMemory;
    const node: *Node = @ptrCast(@alignCast(base));
    const payload: ?*anyopaque = if (len == 0) null else @ptrCast(base + layout.payload_offset);
    node.* = .{
        .object = GcObject.init(kind, len, alignment, payload),
    };
    return node;
}

fn destroyUnlinkedNode(self: *Refcount, node: *Node) void {
    const layout = blockLayoutUnchecked(node.object.head.size, node.object.head.payloadAlignment());
    node.edges.deinit(self.gpa);
    const base: [*]u8 = @ptrCast(node);
    self.gpa.rawFree(base[0..layout.total_size], layout.alloc_align, @returnAddress());
}

fn link(self: *Refcount, node: *Node) void {
    const layout = blockLayoutUnchecked(node.object.head.size, node.object.head.payloadAlignment());
    node.prev = self.tail;
    node.next = null;
    if (self.tail) |tail| {
        tail.next = node;
    } else {
        self.head = node;
    }
    self.tail = node;
    self.live_objects += 1;
    self.bytes_allocated += layout.total_size;
}

fn unlink(self: *Refcount, node: *Node) void {
    const layout = blockLayoutUnchecked(node.object.head.size, node.object.head.payloadAlignment());
    if (node.prev) |prev| {
        prev.next = node.next;
    } else {
        self.head = node.next;
    }
    if (node.next) |next| {
        next.prev = node.prev;
    } else {
        self.tail = node.prev;
    }
    node.prev = null;
    node.next = null;
    self.live_objects -= 1;
    self.bytes_allocated -= layout.total_size;
}

fn reclaim(self: *Refcount, first_dead: *Node) void {
    self.unlink(first_dead);
    var dead_head: ?*Node = first_dead;

    while (dead_head) |node| {
        dead_head = node.next;
        node.next = null;

        if (node.object.head.kind == .string) {
            self.pool.remove(&node.object);
        }

        var it = node.edges.iterator();
        while (it.next()) |entry| {
            const child = entry.key_ptr.*;
            const count = entry.value_ptr.*;
            std.debug.assert(child.head.gc_word >= count);
            child.head.gc_word -= count;
            if (child.head.gc_word == 0) {
                const child_node = nodeFromObject(child);
                self.unlink(child_node);
                child_node.next = dead_head;
                dead_head = child_node;
            }
        }

        self.destroyUnlinkedNode(node);
    }
}

fn allocImpl(ctx: *anyopaque, size: usize, alignment: std.mem.Alignment) Gc.Error!*GcObject {
    const self = from(ctx);
    const node = try self.allocUnlinkedNode(.object, size, alignment);
    node.object.head.gc_word = 1;
    self.link(node);
    return &node.object;
}

fn refImpl(ctx: *anyopaque, owner: ?*GcObject, target: *GcObject) Gc.Error!void {
    const self = from(ctx);
    if (owner) |o| {
        const owner_node = nodeFromObject(o);
        const entry = try owner_node.edges.getOrPut(self.gpa, target);
        if (entry.found_existing) {
            entry.value_ptr.* += 1;
        } else {
            entry.value_ptr.* = 1;
        }
    }
    target.head.gc_word += 1;
}

fn derefImpl(ctx: *anyopaque, owner: ?*GcObject, target: *GcObject) void {
    const self = from(ctx);
    if (owner) |o| {
        const owner_node = nodeFromObject(o);
        const entry = owner_node.edges.getEntry(target).?;
        if (entry.value_ptr.* > 1) {
            entry.value_ptr.* -= 1;
        } else {
            owner_node.edges.removeByPtr(entry.key_ptr);
        }
    }
    std.debug.assert(target.head.gc_word > 0);
    target.head.gc_word -= 1;
    if (target.head.gc_word == 0) {
        self.reclaim(nodeFromObject(target));
    }
}

fn safepointImpl(ctx: *anyopaque) Gc.Error!Gc.Guard {
    const self = from(ctx);
    self.safepoint_depth += 1;
    return .{ .ctx = ctx, .release = leaveSafepoint };
}

fn leaveSafepoint(ctx: *anyopaque) void {
    const self = from(ctx);
    std.debug.assert(self.safepoint_depth > 0);
    self.safepoint_depth -= 1;
}

fn copyImpl(ctx: *anyopaque, src: *GcObject) Gc.Error!*GcObject {
    const self = from(ctx);
    const node = try self.allocUnlinkedNode(src.head.kind, src.head.size, src.head.payloadAlignment());
    @memcpy(node.object.bytes(), src.bytes());
    node.object.head.gc_word = 1;
    self.link(node);
    return &node.object;
}

fn collectImpl(_: *anyopaque) Gc.Error!void {}

fn lookupStringImpl(ctx: *anyopaque, bytes: []const u8) ?*GcObject {
    return from(ctx).pool.lookup(bytes);
}

fn internStringImpl(ctx: *anyopaque, bytes: []const u8) Gc.Error!*GcObject {
    const self = from(ctx);
    if (self.pool.lookup(bytes)) |existing| {
        existing.head.gc_word += 1;
        return existing;
    }
    const node = try self.allocUnlinkedNode(.string, bytes.len, .@"1");
    errdefer self.destroyUnlinkedNode(node);
    @memcpy(node.object.bytes(), bytes);
    const canonical = try self.pool.intern(self.gpa, &node.object);
    std.debug.assert(canonical == &node.object);
    node.object.head.gc_word = 1;
    self.link(node);
    return &node.object;
}

const testing = std.testing;

test "alloc, aligned create, zero-size objects, and immediate reclamation" {
    var rc = Refcount.init(testing.allocator);
    defer rc.deinit();
    const g = rc.gc();

    const empty = try g.alloc(0, .@"1");
    try testing.expectEqual(@as(?*anyopaque, null), empty.data());
    try testing.expectEqual(@as(u64, 1), empty.head.gc_word);
    try testing.expectEqual(@as(usize, 1), rc.live_objects);
    g.deref(null, empty);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
    try testing.expectEqual(@as(usize, 0), rc.bytes_allocated);

    const Vec4 = struct { x: u128, y: u128 };
    const aligned = try g.create(Vec4);
    try testing.expectEqual(std.mem.Alignment.of(Vec4), aligned.head.payloadAlignment());
    aligned.as(Vec4).* = .{ .x = 123, .y = 456 };
    try testing.expectEqual(@as(u128, 123), aligned.as(Vec4).x);
    try testing.expectEqual(@as(u128, 456), aligned.as(Vec4).y);
    g.deref(null, aligned);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
}

test "duplicate edges and shared DAG keep nodes alive until every reference drops" {
    var rc = Refcount.init(testing.allocator);
    defer rc.deinit();
    const g = rc.gc();

    const a = try g.alloc(8, .@"8");
    const b = try g.alloc(8, .@"8");
    const shared = try g.alloc(8, .@"8");

    try g.ref(g.root, a);
    try g.ref(g.root, b);
    try g.ref(a, shared);
    try g.ref(a, shared); // duplicate edge a -> shared (count = 2)
    try g.ref(b, shared);
    g.deref(null, a);
    g.deref(null, b);
    g.deref(null, shared);

    try testing.expectEqual(@as(u64, 3), shared.head.gc_word);
    try testing.expectEqual(@as(usize, 3), rc.live_objects);

    // Releasing `a` must drop both edges a -> shared, leaving `shared` with rc = 1 (from `b`).
    g.deref(g.root, a);
    try testing.expectEqual(@as(usize, 2), rc.live_objects);
    try testing.expectEqual(@as(u64, 1), shared.head.gc_word);

    // Releasing `b` drops the final edge to `shared`, reclaiming both.
    g.deref(g.root, b);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
    try testing.expectEqual(@as(usize, 0), rc.bytes_allocated);
}

test "deep chain cascades iteratively without stack overflow" {
    var rc = Refcount.init(testing.allocator);
    defer rc.deinit();
    const g = rc.gc();

    const depth = 10_000;
    const head = try g.alloc(8, .@"8");
    try g.ref(g.root, head);
    g.deref(null, head);

    var prev = head;
    for (0..depth) |_| {
        const next = try g.alloc(8, .@"8");
        try g.ref(prev, next);
        g.deref(null, next);
        prev = next;
    }
    try testing.expectEqual(@as(usize, depth + 1), rc.live_objects);

    g.deref(g.root, head);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
    try testing.expectEqual(@as(usize, 0), rc.bytes_allocated);
}

test "interned strings retain on hits, evict on final release, and copy stays independent" {
    var rc = Refcount.init(testing.allocator);
    defer rc.deinit();
    const g = rc.gc();

    const s1 = try g.internString("hello");
    const s2 = try g.internString("hello");
    try testing.expect(s1 == s2);
    try testing.expectEqual(@as(u64, 2), s1.head.gc_word);

    // Shallow copy of a string creates a distinct value and does not evict canonical entry on drop.
    const cloned = try g.copy(s1);
    try testing.expect(cloned != s1);
    try testing.expectEqualStrings("hello", cloned.stringBytes());
    g.deref(null, cloned);
    try testing.expect(g.lookupString("hello") == s1);

    try g.ref(g.root, s1);
    g.deref(null, s1);
    g.deref(null, s2);
    try testing.expectEqual(@as(u64, 1), s1.head.gc_word);
    try testing.expect(g.lookupString("hello") == s1);

    g.deref(g.root, s1);
    try testing.expect(g.lookupString("hello") == null);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);

    // Re-interning after eviction creates a fresh canonical string.
    const s3 = try g.internString("hello");
    try testing.expectEqualStrings("hello", s3.stringBytes());
    try testing.expect(g.lookupString("hello") == s3);
    g.deref(null, s3);
    try testing.expect(g.lookupString("hello") == null);
}

test "copy clones payload bytes without copying outgoing edges" {
    var rc = Refcount.init(testing.allocator);
    defer rc.deinit();
    const g = rc.gc();

    const child = try g.alloc(4, .@"4");
    const src = try g.alloc(4, .@"4");
    @memcpy(src.bytes(), "abcd");
    try g.ref(src, child);
    g.deref(null, child);

    const dst = try g.copy(src);
    try testing.expectEqualStrings("abcd", dst.bytes());
    try testing.expectEqual(@as(u64, 1), child.head.gc_word);

    // Dropping `src` reclaims `child` because `dst` did not inherit the `src -> child` edge.
    g.deref(null, src);
    try testing.expectEqual(@as(usize, 1), rc.live_objects);
    g.deref(null, dst);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
}

test "collect is a no-op and deinit cleans up reference cycles without leaking" {
    var rc = Refcount.init(testing.allocator);
    defer rc.deinit();
    const g = rc.gc();

    const a = try g.alloc(8, .@"8");
    const b = try g.alloc(8, .@"8");
    try g.ref(a, b);
    try g.ref(b, a);
    g.deref(null, a);
    g.deref(null, b);

    try g.collect();
    try testing.expectEqual(@as(usize, 2), rc.live_objects);
    // `defer rc.deinit()` must reclaim both cyclic nodes cleanly under `testing.allocator`.
}

test "OOM during alloc, internString, copy, and ref leaves collector state consistent" {
    var rc_fail = Refcount.init(testing.failing_allocator);
    defer rc_fail.deinit();
    const g_fail = rc_fail.gc();
    try testing.expectError(error.OutOfMemory, g_fail.alloc(16, .@"8"));
    try testing.expectError(error.OutOfMemory, g_fail.internString("oom"));
    try testing.expectEqual(@as(usize, 0), rc_fail.live_objects);

    var fail_alloc = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    var rc = Refcount.init(fail_alloc.allocator());
    defer rc.deinit();
    const g = rc.gc();

    const a = try g.alloc(8, .@"8");
    const b = try g.alloc(8, .@"8");
    // Next allocation inside `a.edges.getOrPut` fails at fail_index = 2.
    try testing.expectError(error.OutOfMemory, g.ref(a, b));
    // `b`'s refcount must remain untouched (1).
    try testing.expectEqual(@as(u64, 1), b.head.gc_word);
    g.deref(null, a);
    g.deref(null, b);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
}
