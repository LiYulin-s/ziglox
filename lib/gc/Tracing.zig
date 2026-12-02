//! Generational mark-and-sweep tracing GC backend.
//!
//! Packs collector metadata directly into `GcObject.Header.gc_word` (64-bit:
//! inline root refcount, cached allocation size, and remembered-set membership)
//! and `GcObject.Header.gc_flags` (8-bit: mark bit, root-list membership,
//! mark-stack overflow bit, edge storage mode, inline edge length, and generation).
//!
//! Each collector `Node` fits in a single 64-byte cache line (`next`, 4-slot
//! inline edge buffer spilling to `AutoHashMap` only at >4 edges, and `GcObject`),
//! eliminating per-object hash table allocations for common VM objects (`Closure`,
//! `Upvalue`, `BoundMethod`, `Instance`, binary-tree nodes) and eliminating the
//! root hash table completely via lazy root-array compaction.
//!
//! Marking uses a stack-local fixed worklist with a zero-allocation overflow
//! fallback and skips leaf objects (`inline_len == 0`) directly from `gc_flags`.
//! `gc.ref(owner, target)` acts as an explicit write barrier for Old -> Young
//! edges; Minor GC sweeps only the Young list and promotes survivors to Old,
//! while explicit `collect()` or Old-generation growth triggers a full Major GC.
//!
//! Instances must stay pinned in memory once `gc()` is called (`Gc.root` points
//! to `self.root_object`).

const std = @import("std");
const Gc = @import("../value/Gc.zig");
const GcObject = @import("../value/gc_object.zig").GcObject;
const StringPool = Gc.StringPool;
const Tracing = @This();

const inline_edge_cap: usize = 4;
const gray_stack_cap: usize = 2048;

const GcFlags = packed struct(u8) {
    marked: bool = false,
    in_roots: bool = false,
    overflow: bool = false,
    edges_is_map: bool = false,
    inline_len: u3 = 0,
    is_old: bool = false,
};

const GcWord = packed struct(u64) {
    /// Direct O(1) root reference count (`gc.ref(gc.root, target)`).
    root_count: u32 = 0,
    /// Cached total allocation block size; `0` falls back to `blockLayoutUnchecked`.
    alloc_bytes: u31 = 0,
    /// Whether this Old-generation node is currently recorded in `remembered`.
    in_remembered: bool = false,
};

pub const Options = struct {
    initial_threshold: usize = 64 * 1024,
    growth_factor: usize = 2,
};

const EdgeMap = std.AutoHashMapUnmanaged(*GcObject, usize);

const EdgeStorage = extern union {
    inlined: [inline_edge_cap]*GcObject,
    /// Heap-allocated `EdgeMap` (used only when an object exceeds `inline_edge_cap` edges).
    map_ptr: *EdgeMap,
};

const Node = struct {
    next: ?*Node = null,
    edges: EdgeStorage = .{ .inlined = undefined },
    object: GcObject,
};

const BlockLayout = struct {
    alloc_align: std.mem.Alignment,
    payload_offset: usize,
    total_size: usize,
};

comptime {
    std.debug.assert(@sizeOf(GcFlags) == 1 and @bitSizeOf(GcFlags) == 8);
    std.debug.assert(@sizeOf(GcWord) == 8 and @bitSizeOf(GcWord) == 64);
    std.debug.assert(@sizeOf(Node) == 64 and @alignOf(Node) == 8);
}

gpa: std.mem.Allocator,
pool: StringPool = .{},
root_object: GcObject = GcObject.init(.root, 0, .@"1", null),
roots: std.ArrayListUnmanaged(*GcObject) = .empty,
remembered: std.ArrayListUnmanaged(*Node) = .empty,
young_head: ?*Node = null,
old_head: ?*Node = null,
live_objects: usize = 0,
bytes_allocated: usize = 0,
old_bytes: usize = 0,
min_threshold: usize,
next_gc_bytes: usize,
next_major_bytes: usize,
growth_factor: usize,
collections: usize = 0,
minor_collections: usize = 0,
major_collections: usize = 0,
safepoint_depth: usize = 0,

pub fn init(gpa: std.mem.Allocator, options: Options) Tracing {
    std.debug.assert(options.growth_factor >= 1);
    return .{
        .gpa = gpa,
        .min_threshold = options.initial_threshold,
        .next_gc_bytes = options.initial_threshold,
        .next_major_bytes = options.initial_threshold *| options.growth_factor,
        .growth_factor = options.growth_factor,
    };
}

pub fn deinit(self: *Tracing) void {
    self.roots.deinit(self.gpa);
    self.remembered.deinit(self.gpa);
    self.destroyList(self.young_head);
    self.destroyList(self.old_head);
    self.young_head = null;
    self.old_head = null;
    self.live_objects = 0;
    self.bytes_allocated = 0;
    self.old_bytes = 0;
    self.pool.deinit(self.gpa);
}

pub fn gc(self: *Tracing) Gc {
    return .{
        .ctx = self,
        .vtable = &vtable,
        .root = &self.root_object,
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

inline fn from(ctx: *anyopaque) *Tracing {
    return @ptrCast(@alignCast(ctx));
}

inline fn nodeFromObject(obj: *GcObject) *Node {
    return @fieldParentPtr("object", obj);
}

inline fn readFlags(obj: *const GcObject) GcFlags {
    return @bitCast(obj.head.gc_flags);
}

inline fn writeFlags(obj: *GcObject, flags: GcFlags) void {
    obj.head.gc_flags = @bitCast(flags);
}

inline fn readWord(obj: *const GcObject) GcWord {
    return @bitCast(obj.head.gc_word);
}

inline fn writeWord(obj: *GcObject, word: GcWord) void {
    obj.head.gc_word = @bitCast(word);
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

inline fn nodeTotalSize(node: *const Node) usize {
    const cached = readWord(&node.object).alloc_bytes;
    if (cached != 0) return cached;
    return blockLayoutUnchecked(node.object.head.size, node.object.head.payloadAlignment()).total_size;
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
    const cached: u31 = if (layout.total_size <= std.math.maxInt(u31))
        @intCast(layout.total_size)
    else
        0;
    writeWord(&node.object, .{ .alloc_bytes = cached });
    return node;
}

fn destroyUnlinkedNode(self: *Tracing, node: *Node) void {
    const flags = readFlags(&node.object);
    if (flags.edges_is_map) {
        node.edges.map_ptr.deinit(self.gpa);
        self.gpa.destroy(node.edges.map_ptr);
    }
    const total_size = nodeTotalSize(node);
    const alloc_align = node.object.head.payloadAlignment().max(.of(Node));
    const base: [*]u8 = @ptrCast(node);
    self.gpa.rawFree(base[0..total_size], alloc_align, @returnAddress());
}

fn destroyList(self: *Tracing, head: ?*Node) void {
    var cursor = head;
    while (cursor) |node| {
        const next = node.next;
        self.destroyUnlinkedNode(node);
        cursor = next;
    }
}

inline fn linkYoung(self: *Tracing, node: *Node) void {
    node.next = self.young_head;
    self.young_head = node;
    self.live_objects += 1;
    self.bytes_allocated += nodeTotalSize(node);
}

inline fn reclaimDeadNode(self: *Tracing, node: *Node) void {
    if (node.object.head.kind == .string) {
        self.pool.remove(&node.object);
    }
    const total_size = nodeTotalSize(node);
    self.live_objects -= 1;
    self.bytes_allocated -= total_size;
    self.destroyUnlinkedNode(node);
}

fn addEdge(self: *Tracing, owner_node: *Node, target: *GcObject) Gc.Error!void {
    var flags = readFlags(&owner_node.object);
    if (!flags.edges_is_map) {
        const len: usize = flags.inline_len;
        if (len < inline_edge_cap) {
            owner_node.edges.inlined[len] = target;
            flags.inline_len = @intCast(len + 1);
            writeFlags(&owner_node.object, flags);
            return;
        }

        // Spill 4 inline edges + new target into a heap EdgeMap atomically.
        const map = try self.gpa.create(EdgeMap);
        errdefer self.gpa.destroy(map);
        map.* = .empty;
        errdefer map.deinit(self.gpa);
        try map.ensureTotalCapacity(self.gpa, 8);
        for (owner_node.edges.inlined[0..inline_edge_cap]) |existing| {
            const gop = map.getOrPutAssumeCapacity(existing);
            if (gop.found_existing) {
                gop.value_ptr.* += 1;
            } else {
                gop.value_ptr.* = 1;
            }
        }
        const gop = map.getOrPutAssumeCapacity(target);
        if (gop.found_existing) {
            gop.value_ptr.* += 1;
        } else {
            gop.value_ptr.* = 1;
        }
        owner_node.edges = .{ .map_ptr = map };
        flags.edges_is_map = true;
        flags.inline_len = 0;
        writeFlags(&owner_node.object, flags);
        return;
    }

    const entry = try owner_node.edges.map_ptr.getOrPut(self.gpa, target);
    if (entry.found_existing) {
        entry.value_ptr.* += 1;
    } else {
        entry.value_ptr.* = 1;
    }
}

fn removeEdge(owner_node: *Node, target: *GcObject) void {
    var flags = readFlags(&owner_node.object);
    if (!flags.edges_is_map) {
        const len: usize = flags.inline_len;
        std.debug.assert(len > 0);
        for (0..len) |i| {
            if (owner_node.edges.inlined[i] == target) {
                const last = len - 1;
                owner_node.edges.inlined[i] = owner_node.edges.inlined[last];
                flags.inline_len = @intCast(last);
                writeFlags(&owner_node.object, flags);
                return;
            }
        }
        unreachable;
    }

    const entry = owner_node.edges.map_ptr.getEntry(target).?;
    if (entry.value_ptr.* > 1) {
        entry.value_ptr.* -= 1;
    } else {
        owner_node.edges.map_ptr.removeByPtr(entry.key_ptr);
    }
}

const MarkState = struct {
    buf: [gray_stack_cap]*Node = undefined,
    len: usize = 0,
    overflow: bool = false,
    minor_only: bool,

    inline fn markObject(self: *MarkState, target: *GcObject) void {
        var flags = readFlags(target);
        if (self.minor_only and flags.is_old) return;
        if (flags.marked) return;
        flags.marked = true;

        // Fast path for leaf objects (strings, tables, native methods, empty objects):
        // avoid `nodeFromObject` and stack push/pop completely.
        if (!flags.edges_is_map and flags.inline_len == 0) {
            writeFlags(target, flags);
            return;
        }

        if (self.len < gray_stack_cap) {
            writeFlags(target, flags);
            self.buf[self.len] = nodeFromObject(target);
            self.len += 1;
        } else {
            flags.overflow = true;
            writeFlags(target, flags);
            self.overflow = true;
        }
    }

    fn markChildren(self: *MarkState, owner: *Node) void {
        const flags = readFlags(&owner.object);
        if (!flags.edges_is_map) {
            const len: usize = flags.inline_len;
            for (owner.edges.inlined[0..len]) |target| {
                self.markObject(target);
            }
            return;
        }

        var it = owner.edges.map_ptr.keyIterator();
        while (it.next()) |target_ptr| {
            self.markObject(target_ptr.*);
        }
    }

    fn refillFromList(self: *MarkState, head: ?*Node) void {
        var cursor = head;
        while (cursor) |node| {
            var flags = readFlags(&node.object);
            if (flags.overflow) {
                if (self.len < gray_stack_cap) {
                    flags.overflow = false;
                    writeFlags(&node.object, flags);
                    self.buf[self.len] = node;
                    self.len += 1;
                } else {
                    self.overflow = true;
                    return;
                }
            }
            cursor = node.next;
        }
    }

    fn drain(self: *MarkState, young_head: ?*Node, old_head: ?*Node) void {
        while (true) {
            while (self.len > 0) {
                self.len -= 1;
                self.markChildren(self.buf[self.len]);
            }
            if (!self.overflow) break;
            self.overflow = false;
            self.refillFromList(young_head);
            if (!self.minor_only) {
                self.refillFromList(old_head);
            }
        }
    }
};

fn compactAndMarkRoots(self: *Tracing, mark: *MarkState) void {
    var w: usize = 0;
    for (self.roots.items) |target| {
        if (readWord(target).root_count > 0) {
            self.roots.items[w] = target;
            w += 1;
            mark.markObject(target);
        } else {
            var flags = readFlags(target);
            flags.in_roots = false;
            writeFlags(target, flags);
        }
    }
    self.roots.shrinkRetainingCapacity(w);
}

fn collectMinor(self: *Tracing) void {
    var mark: MarkState = .{ .minor_only = true };

    // 1. Mark reachable Young objects from live roots and the Old -> Young remembered set.
    self.compactAndMarkRoots(&mark);

    for (self.remembered.items) |old_node| {
        var word = readWord(&old_node.object);
        word.in_remembered = false;
        writeWord(&old_node.object, word);
        mark.markChildren(old_node);
    }
    self.remembered.clearRetainingCapacity();

    mark.drain(self.young_head, self.old_head);

    // 2. Sweep Young list; promote all Young survivors to Old (leaving Young empty so
    //    no Old -> Young edges exist after Minor GC).
    var cursor = self.young_head;
    self.young_head = null;
    while (cursor) |node| {
        const next = node.next;
        var flags = readFlags(&node.object);
        if (flags.marked) {
            flags.marked = false;
            flags.is_old = true;
            writeFlags(&node.object, flags);
            node.next = self.old_head;
            self.old_head = node;
            self.old_bytes += nodeTotalSize(node);
        } else {
            self.reclaimDeadNode(node);
        }
        cursor = next;
    }

    // 3. Update collection stats and next threshold.
    self.collections += 1;
    self.minor_collections += 1;
    self.next_gc_bytes = @max(self.min_threshold, self.bytes_allocated *| self.growth_factor);
}

fn collectMajor(self: *Tracing) void {
    var mark: MarkState = .{ .minor_only = false };

    // 1. Clear remembered set (Major GC traces both generations and promotes all survivors).
    for (self.remembered.items) |old_node| {
        var word = readWord(&old_node.object);
        word.in_remembered = false;
        writeWord(&old_node.object, word);
    }
    self.remembered.clearRetainingCapacity();

    // 2. Mark entire reachable graph across both generations.
    self.compactAndMarkRoots(&mark);
    mark.drain(self.young_head, self.old_head);

    // 3. Sweep Old list in place.
    var prev_ptr: *?*Node = &self.old_head;
    while (prev_ptr.*) |node| {
        var flags = readFlags(&node.object);
        if (flags.marked) {
            flags.marked = false;
            writeFlags(&node.object, flags);
            prev_ptr = &node.next;
        } else {
            prev_ptr.* = node.next;
            self.old_bytes -= nodeTotalSize(node);
            self.reclaimDeadNode(node);
        }
    }

    // 4. Sweep Young list and promote surviving Young objects into Old.
    var cursor = self.young_head;
    self.young_head = null;
    while (cursor) |node| {
        const next = node.next;
        var flags = readFlags(&node.object);
        if (flags.marked) {
            flags.marked = false;
            flags.is_old = true;
            writeFlags(&node.object, flags);
            node.next = self.old_head;
            self.old_head = node;
            self.old_bytes += nodeTotalSize(node);
        } else {
            self.reclaimDeadNode(node);
        }
        cursor = next;
    }

    // 5. Update collection stats and next thresholds.
    self.collections += 1;
    self.major_collections += 1;
    self.next_gc_bytes = @max(self.min_threshold, self.bytes_allocated *| self.growth_factor);
    self.next_major_bytes = @max(
        self.min_threshold *| self.growth_factor,
        self.old_bytes *| self.growth_factor,
    );
}

fn allocImpl(ctx: *anyopaque, size: usize, alignment: std.mem.Alignment) Gc.Error!*GcObject {
    const self = from(ctx);
    const node = try self.allocUnlinkedNode(.object, size, alignment);
    self.linkYoung(node);
    return &node.object;
}

fn refImpl(ctx: *anyopaque, owner: ?*GcObject, target: *GcObject) Gc.Error!void {
    const o = owner orelse return;
    const self = from(ctx);
    if (o == &self.root_object) {
        var flags = readFlags(target);
        if (!flags.in_roots) {
            try self.roots.append(self.gpa, target);
            flags.in_roots = true;
            writeFlags(target, flags);
        }
        var word = readWord(target);
        std.debug.assert(word.root_count < std.math.maxInt(u32));
        word.root_count += 1;
        writeWord(target, word);
        return;
    }

    const owner_node = nodeFromObject(o);
    const owner_flags = readFlags(o);
    const target_flags = readFlags(target);
    if (owner_flags.is_old and !target_flags.is_old) {
        var owner_word = readWord(o);
        if (!owner_word.in_remembered) {
            try self.remembered.append(self.gpa, owner_node);
            owner_word.in_remembered = true;
            writeWord(o, owner_word);
        }
    }
    try self.addEdge(owner_node, target);
}

fn derefImpl(ctx: *anyopaque, owner: ?*GcObject, target: *GcObject) void {
    const o = owner orelse return;
    const self = from(ctx);
    if (o == &self.root_object) {
        var word = readWord(target);
        std.debug.assert(word.root_count > 0);
        word.root_count -= 1;
        writeWord(target, word);
        return;
    }
    removeEdge(nodeFromObject(o), target);
}

fn safepointImpl(ctx: *anyopaque) Gc.Error!Gc.Guard {
    const self = from(ctx);
    if (self.safepoint_depth == 0 and self.bytes_allocated >= self.next_gc_bytes) {
        if (self.old_bytes >= self.next_major_bytes) {
            self.collectMajor();
        } else {
            self.collectMinor();
        }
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
    self.linkYoung(node);
    return &node.object;
}

fn collectImpl(ctx: *anyopaque) Gc.Error!void {
    from(ctx).collectMajor();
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
    self.linkYoung(node);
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

test "inline edges handle 0..4 edges with duplicates and spill cleanly to map on 5th edge" {
    var tr = Tracing.init(testing.allocator, .{});
    defer tr.deinit();
    const g = tr.gc();

    const owner = try g.alloc(8, .@"8");
    try g.ref(g.root, owner);

    var children: [6]*GcObject = undefined;
    for (&children) |*c| c.* = try g.alloc(8, .@"8");

    // 4 inline edges including a duplicate: stays in inline mode (no heap map).
    try g.ref(owner, children[0]);
    try g.ref(owner, children[0]);
    try g.ref(owner, children[1]);
    try g.ref(owner, children[2]);
    try testing.expect(!readFlags(owner).edges_is_map);
    try testing.expectEqual(@as(u3, 4), readFlags(owner).inline_len);

    // Removing one duplicate still keeps children[0] reachable in inline mode.
    g.deref(owner, children[0]);
    try testing.expectEqual(@as(u3, 3), readFlags(owner).inline_len);
    try g.ref(owner, children[3]);
    try testing.expect(!readFlags(owner).edges_is_map);

    // 5th edge spills to heap map and preserves all existing edges.
    try g.ref(owner, children[4]);
    try testing.expect(readFlags(owner).edges_is_map);
    try g.ref(owner, children[5]);

    try g.collect();
    try testing.expectEqual(@as(usize, 7), tr.live_objects);

    g.deref(owner, children[5]);
    try g.collect();
    try testing.expectEqual(@as(usize, 6), tr.live_objects);

    g.deref(g.root, owner);
    try g.collect();
    try testing.expectEqual(@as(usize, 0), tr.live_objects);
}

test "root_count deduplicates repeated root transitions and compacts lazily on collect" {
    var tr = Tracing.init(testing.allocator, .{});
    defer tr.deinit();
    const g = tr.gc();

    const obj = try g.alloc(8, .@"8");
    try g.ref(g.root, obj);
    try g.ref(g.root, obj);
    g.deref(g.root, obj);
    g.deref(g.root, obj);
    // Re-rooting before collection reuses the existing roots slot without duplicating.
    try g.ref(g.root, obj);
    try testing.expectEqual(@as(usize, 1), tr.roots.items.len);
    try testing.expectEqual(@as(u32, 1), readWord(obj).root_count);

    try g.collect();
    try testing.expectEqual(@as(usize, 1), tr.live_objects);
    try testing.expectEqual(@as(usize, 1), tr.roots.items.len);

    g.deref(g.root, obj);
    try g.collect();
    try testing.expectEqual(@as(usize, 0), tr.live_objects);
    try testing.expectEqual(@as(usize, 0), tr.roots.items.len);
}

test "generational write barrier preserves Old -> Young subgraphs during Minor GC and reclaims Old cycles on Major GC" {
    var tr = Tracing.init(testing.allocator, .{ .initial_threshold = 256, .growth_factor = 2 });
    defer tr.deinit();
    const g = tr.gc();

    // Promote `old_parent` into Old generation via a Minor GC at safepoint.
    const old_parent = try g.alloc(300, .@"8");
    try g.ref(g.root, old_parent);
    {
        const guard = try g.safepoint();
        defer guard.deinit();
    }
    try testing.expectEqual(@as(usize, 1), tr.minor_collections);
    try testing.expectEqual(@as(usize, 0), tr.major_collections);
    try testing.expect(readFlags(old_parent).is_old);

    // Attach a Young subgraph (`young_child -> young_leaf`) to `old_parent`, plus Young garbage.
    const young_child = try g.alloc(300, .@"8");
    const young_leaf = try g.alloc(64, .@"8");
    try g.ref(young_child, young_leaf);
    try g.ref(old_parent, young_child);
    try testing.expect(readWord(old_parent).in_remembered);
    _ = try g.alloc(300, .@"8"); // unreachable Young garbage

    // Trigger another Minor GC: `young_child` & `young_leaf` must survive via remembered set; garbage swept.
    {
        const guard = try g.safepoint();
        defer guard.deinit();
    }
    try testing.expectEqual(@as(usize, 2), tr.minor_collections);
    try testing.expectEqual(@as(usize, 3), tr.live_objects);
    try testing.expect(readFlags(young_child).is_old);
    try testing.expect(readFlags(young_leaf).is_old);
    try testing.expectEqual(@as(usize, 0), tr.remembered.items.len);

    // Create an unreachable Old cycle and verify automatic Major GC reclaims it once old_bytes >= next_major_bytes.
    try g.ref(young_leaf, old_parent);
    g.deref(g.root, old_parent);
    _ = try g.alloc(2048, .@"8"); // push bytes_allocated past next_gc_bytes while old_bytes >= next_major_bytes
    {
        const guard = try g.safepoint();
        defer guard.deinit();
    }
    try testing.expectEqual(@as(usize, 1), tr.major_collections);
    try testing.expectEqual(@as(usize, 0), tr.live_objects);
    try testing.expectEqual(@as(usize, 0), tr.old_bytes);
}

test "wide fan-out triggers mark-stack overflow fallback without heap allocation" {
    var tr = Tracing.init(testing.allocator, .{});
    defer tr.deinit();
    const g = tr.gc();

    // Create > gray_stack_cap non-leaf children under one root parent so `gray_buf` overflows.
    const fanout = gray_stack_cap + 256;
    const hub = try g.alloc(8, .@"8");
    try g.ref(g.root, hub);

    for (0..fanout) |_| {
        const mid = try g.alloc(8, .@"8");
        const leaf = try g.alloc(8, .@"8");
        try g.ref(mid, leaf);
        try g.ref(hub, mid);
    }

    try g.collect();
    try testing.expectEqual(@as(usize, 1 + fanout * 2), tr.live_objects);

    g.deref(g.root, hub);
    try g.collect();
    try testing.expectEqual(@as(usize, 0), tr.live_objects);
}
