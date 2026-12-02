//! Mark-and-sweep tracing GC backend.
//!
//! Tracks outgoing `owner -> target` reference edges (with multiplicity) in a
//! collector-owned `Node` wrapping each `GcObject`. `GcObject.Header.gc_flags` bit 0
//! stores the mark bit, and `Node.gray_next` forms an intrusive gray stack so
//! `collect()` performs zero heap allocations and cannot fail with OOM.
//!
//! Allocation, copying, and string interning never trigger collection implicitly.
//! Collection runs on explicit `collect()` or when entering an outermost
//! `safepoint()` while `bytes_allocated >= next_gc_bytes`.
//!
//! Instances must stay pinned in memory once `gc()` is called (`Gc.root` points
//! to `self.root_node.object`).

const std = @import("std");
const Gc = @import("../value/Gc.zig");
const GcObject = @import("../value/gc_object.zig").GcObject;
const StringPool = Gc.StringPool;
const Tracing = @This();

const flag_marked: u8 = 0x01;

pub const Options = struct {
    initial_threshold: usize = 64 * 1024,
    growth_factor: usize = 2,
};

const Node = struct {
    prev: ?*Node = null,
    next: ?*Node = null,
    gray_next: ?*Node = null,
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
min_threshold: usize,
next_gc_bytes: usize,
growth_factor: usize,
collections: usize = 0,
safepoint_depth: usize = 0,

pub fn init(gpa: std.mem.Allocator, options: Options) Tracing {
    std.debug.assert(options.growth_factor >= 1);
    return .{
        .gpa = gpa,
        .min_threshold = options.initial_threshold,
        .next_gc_bytes = options.initial_threshold,
        .growth_factor = options.growth_factor,
    };
}

pub fn deinit(self: *Tracing) void {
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

pub fn gc(self: *Tracing) Gc {
    return .{
        .ctx = self,
        .vtable = &vtable,
        .root = &self.root_node.object,
    };
}

pub fn inSafepoint(self: *const Tracing) bool {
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

fn from(ctx: *anyopaque) *Tracing {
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

fn allocUnlinkedNode(self: *Tracing, kind: GcObject.Kind, size: usize, alignment: std.mem.Alignment) Gc.Error!*Node {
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

fn destroyUnlinkedNode(self: *Tracing, node: *Node) void {
    const layout = blockLayoutUnchecked(node.object.head.size, node.object.head.payloadAlignment());
    node.edges.deinit(self.gpa);
    const base: [*]u8 = @ptrCast(node);
    self.gpa.rawFree(base[0..layout.total_size], layout.alloc_align, @returnAddress());
}

fn link(self: *Tracing, node: *Node) void {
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

fn unlink(self: *Tracing, node: *Node) void {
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

fn markChildren(owner: *Node, gray_head: *?*Node) void {
    var it = owner.edges.keyIterator();
    while (it.next()) |target_ptr| {
        const target = target_ptr.*;
        if ((target.head.gc_flags & flag_marked) != 0) continue;
        target.head.gc_flags |= flag_marked;
        const target_node = nodeFromObject(target);
        target_node.gray_next = gray_head.*;
        gray_head.* = target_node;
    }
}

fn collectNow(self: *Tracing) void {
    // 1. Mark reachable graph from `root_node` using the intrusive gray stack.
    self.root_node.object.head.gc_flags |= flag_marked;
    var gray_head: ?*Node = null;
    markChildren(&self.root_node, &gray_head);

    while (gray_head) |node| {
        gray_head = node.gray_next;
        node.gray_next = null;
        markChildren(node, &gray_head);
    }
    self.root_node.object.head.gc_flags &= ~flag_marked;

    // 2. Sweep unmarked objects; evict interned strings before freeing bytes.
    var cursor = self.head;
    while (cursor) |node| {
        const next = node.next;
        if ((node.object.head.gc_flags & flag_marked) != 0) {
            node.object.head.gc_flags &= ~flag_marked;
        } else {
            if (node.object.head.kind == .string) {
                self.pool.remove(&node.object);
            }
            self.unlink(node);
            self.destroyUnlinkedNode(node);
        }
        cursor = next;
    }

    // 3. Update collection stats and next threshold.
    self.collections += 1;
    self.next_gc_bytes = @max(self.min_threshold, self.bytes_allocated *| self.growth_factor);
}

fn allocImpl(ctx: *anyopaque, size: usize, alignment: std.mem.Alignment) Gc.Error!*GcObject {
    const self = from(ctx);
    const node = try self.allocUnlinkedNode(.object, size, alignment);
    self.link(node);
    return &node.object;
}

fn refImpl(ctx: *anyopaque, owner: ?*GcObject, target: *GcObject) Gc.Error!void {
    const o = owner orelse return;
    const self = from(ctx);
    const owner_node = nodeFromObject(o);
    const entry = try owner_node.edges.getOrPut(self.gpa, target);
    if (entry.found_existing) {
        entry.value_ptr.* += 1;
    } else {
        entry.value_ptr.* = 1;
    }
}

fn derefImpl(_: *anyopaque, owner: ?*GcObject, target: *GcObject) void {
    const o = owner orelse return;
    const owner_node = nodeFromObject(o);
    const entry = owner_node.edges.getEntry(target).?;
    if (entry.value_ptr.* > 1) {
        entry.value_ptr.* -= 1;
    } else {
        owner_node.edges.removeByPtr(entry.key_ptr);
    }
}

fn safepointImpl(ctx: *anyopaque) Gc.Error!Gc.Guard {
    const self = from(ctx);
    if (self.safepoint_depth == 0 and self.bytes_allocated >= self.next_gc_bytes) {
        self.collectNow();
    }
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
    self.link(node);
    return &node.object;
}

fn collectImpl(ctx: *anyopaque) Gc.Error!void {
    from(ctx).collectNow();
}

fn lookupStringImpl(ctx: *anyopaque, bytes: []const u8) ?*GcObject {
    return from(ctx).pool.lookup(bytes);
}

fn internStringImpl(ctx: *anyopaque, bytes: []const u8) Gc.Error!*GcObject {
    const self = from(ctx);
    if (self.pool.lookup(bytes)) |existing| {
        return existing;
    }
    const node = try self.allocUnlinkedNode(.string, bytes.len, .@"1");
    errdefer self.destroyUnlinkedNode(node);
    @memcpy(node.object.bytes(), bytes);
    const canonical = try self.pool.intern(self.gpa, &node.object);
    std.debug.assert(canonical == &node.object);
    self.link(node);
    return &node.object;
}

const testing = std.testing;

test "unrooted objects survive allocation until collect, then get swept" {
    var tr = Tracing.init(testing.allocator, .{});
    defer tr.deinit();
    const g = tr.gc();

    const temp = try g.alloc(32, .@"8");
    const keep = try g.alloc(16, .@"8");
    try g.ref(g.root, keep);
    g.deref(null, temp);
    g.deref(null, keep);

    // No implicit collection during alloc.
    try testing.expectEqual(@as(usize, 2), tr.live_objects);
    try testing.expectEqual(@as(usize, 0), tr.collections);

    try g.collect();
    try testing.expectEqual(@as(usize, 1), tr.live_objects);
    try testing.expectEqual(@as(usize, 1), tr.collections);

    g.deref(g.root, keep);
    try g.collect();
    try testing.expectEqual(@as(usize, 0), tr.live_objects);
    try testing.expectEqual(@as(usize, 0), tr.bytes_allocated);
}

test "transitive reachability, duplicate edges, and cycles are marked and swept accurately" {
    var tr = Tracing.init(testing.allocator, .{});
    defer tr.deinit();
    const g = tr.gc();

    const a = try g.alloc(8, .@"8");
    const b = try g.alloc(8, .@"8");
    const self_loop = try g.alloc(8, .@"8");

    try g.ref(g.root, a);
    try g.ref(g.root, a); // duplicate root edge
    try g.ref(a, b);
    try g.ref(b, a); // cycle a <-> b
    try g.ref(a, self_loop);
    try g.ref(self_loop, self_loop); // self-loop

    try g.collect();
    try testing.expectEqual(@as(usize, 3), tr.live_objects);

    // Dropping one of two root edges still keeps the entire cycle alive.
    g.deref(g.root, a);
    try g.collect();
    try testing.expectEqual(@as(usize, 3), tr.live_objects);

    // Dropping the last root edge makes the cycle and self-loop collectible.
    g.deref(g.root, a);
    try g.collect();
    try testing.expectEqual(@as(usize, 0), tr.live_objects);
    try testing.expectEqual(@as(usize, 0), tr.bytes_allocated);
}

test "deep object chain marks iteratively with zero heap allocation" {
    var tr = Tracing.init(testing.allocator, .{});
    defer tr.deinit();
    const g = tr.gc();

    const depth = 10_000;
    const head = try g.alloc(8, .@"8");
    try g.ref(g.root, head);
    var prev = head;
    for (0..depth) |_| {
        const next = try g.alloc(8, .@"8");
        try g.ref(prev, next);
        prev = next;
    }

    try g.collect();
    try testing.expectEqual(@as(usize, depth + 1), tr.live_objects);

    g.deref(g.root, head);
    try g.collect();
    try testing.expectEqual(@as(usize, 0), tr.live_objects);
}

test "safepoint triggers threshold-based collection and adjusts next threshold" {
    var tr = Tracing.init(testing.allocator, .{ .initial_threshold = 256, .growth_factor = 2 });
    defer tr.deinit();
    const g = tr.gc();

    // Allocate below threshold: safepoint should not collect.
    const small = try g.alloc(8, .@"8");
    _ = small;
    {
        const guard = try g.safepoint();
        defer guard.deinit();
        try testing.expect(tr.inSafepoint());
        try testing.expectEqual(@as(usize, 0), tr.collections);
        try testing.expectEqual(@as(usize, 1), tr.live_objects);
    }
    try testing.expect(!tr.inSafepoint());

    // Push bytes_allocated past 256: outermost safepoint triggers collection.
    const kept = try g.alloc(300, .@"8");
    try g.ref(g.root, kept);
    _ = try g.alloc(300, .@"8"); // unrooted garbage
    try testing.expectEqual(@as(usize, 0), tr.collections);

    {
        const guard = try g.safepoint();
        defer guard.deinit();
        try testing.expectEqual(@as(usize, 1), tr.collections);
        try testing.expectEqual(@as(usize, 1), tr.live_objects);
        try testing.expectEqual(tr.bytes_allocated * 2, tr.next_gc_bytes);
    }

    g.deref(g.root, kept);
    try g.collect();
    try testing.expectEqual(@as(usize, 0), tr.live_objects);
    try testing.expectEqual(@as(usize, 256), tr.next_gc_bytes);
}

test "interned strings stay live while reachable and evict from StringPool on sweep" {
    var tr = Tracing.init(testing.allocator, .{});
    defer tr.deinit();
    const g = tr.gc();

    const live = try g.internString("keep");
    const live_again = try g.internString("keep");
    try testing.expect(live == live_again);
    try g.ref(g.root, live);

    const dead = try g.internString("drop");
    try testing.expect(g.lookupString("drop") == dead);

    // Shallow-copied string is not interned and does not evict canonical `live` when swept.
    const cloned = try g.copy(live);
    try testing.expect(cloned != live);
    try testing.expectEqualStrings("keep", cloned.stringBytes());

    try g.collect();
    try testing.expect(g.lookupString("keep") == live);
    try testing.expect(g.lookupString("drop") == null);
    try testing.expectEqual(@as(usize, 1), tr.live_objects);

    g.deref(g.root, live);
    try g.collect();
    try testing.expect(g.lookupString("keep") == null);
    try testing.expectEqual(@as(usize, 0), tr.live_objects);
}

test "copy clones payload bytes without copying outgoing edges" {
    var tr = Tracing.init(testing.allocator, .{});
    defer tr.deinit();
    const g = tr.gc();

    const child = try g.alloc(4, .@"4");
    const src = try g.alloc(4, .@"4");
    @memcpy(src.bytes(), "wxyz");
    try g.ref(src, child);

    const dst = try g.copy(src);
    try testing.expectEqualStrings("wxyz", dst.bytes());
    try g.ref(g.root, dst);

    // `src` and `child` are unrooted; `dst` must NOT keep `child` alive.
    try g.collect();
    try testing.expectEqual(@as(usize, 1), tr.live_objects);
    try testing.expectEqualStrings("wxyz", dst.bytes());

    g.deref(g.root, dst);
    try g.collect();
    try testing.expectEqual(@as(usize, 0), tr.live_objects);
}
