//! Runtime VM values and GC-managed heap object layouts.
//!
//! Every `.object` value allocated by the VM starts with `tag: Tag` at byte
//! offset 0 (enforced by `extern struct` layouts). All dynamic storage —
//! closure upvalue arrays and `GcTable` hash buckets — lives in GC allocations
//! so both `Refcount` and `Tracing` reclaim every byte without finalizers.

const std = @import("std");
const bytecode = @import("../bytecode.zig");
const Gc = @import("../value/Gc.zig");
const Value = @import("../value/Value.zig");

pub const Symbol = bytecode.Symbol;

/// Ergonomic register/variable slot value.
pub const Slot = union(enum) {
    nil,
    boolean: bool,
    number: f64,
    heap: *Value,

    pub fn isTruthy(self: Slot) bool {
        return switch (self) {
            .nil => false,
            .boolean => |b| b,
            .number, .heap => true,
        };
    }

    pub fn eql(a: Slot, b: Slot) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .nil => true,
            .boolean => |v| v == b.boolean,
            .number => |v| v == b.number,
            .heap => |v| blk: {
                const other = b.heap;
                if (v == other) break :blk true;
                if (v.head.kind == .string and other.head.kind == .string) {
                    break :blk std.mem.eql(u8, v.stringBytes(), other.stringBytes());
                }
                break :blk false;
            },
        };
    }
};

/// ABI-stable slot representation for embedding inside `extern struct` heap objects.
pub const RawSlot = extern struct {
    pub const Kind = enum(u8) {
        nil,
        boolean,
        number,
        heap,
    };

    kind: Kind = .nil,
    data: Value.Data = .{ .number = 0 },

    pub const nil: RawSlot = .{};

    pub fn fromSlot(slot: Slot) RawSlot {
        return switch (slot) {
            .nil => .nil,
            .boolean => |b| .{ .kind = .boolean, .data = .{ .boolean = b } },
            .number => |n| .{ .kind = .number, .data = .{ .number = n } },
            .heap => |v| .{ .kind = .heap, .data = .{ .heap = v } },
        };
    }

    pub fn toSlot(self: RawSlot) Slot {
        return switch (self.kind) {
            .nil => .nil,
            .boolean => .{ .boolean = self.data.boolean },
            .number => .{ .number = self.data.number },
            .heap => .{ .heap = @ptrCast(@alignCast(self.data.heap.?)) },
        };
    }
};

/// Discriminator stored at byte offset 0 of every VM-managed `.object` payload.
pub const Tag = enum(u8) {
    closure,
    upvalue,
    class,
    instance,
    bound_method,
    native_method,
    table,
};

pub fn tagOf(val: *const Value) Tag {
    std.debug.assert(val.head.kind == .object);
    return @as(*const Tag, @ptrCast(@alignCast(val.heapData().?))).*;
}

/// Function closure with an inline trailing `[upvalue_count]*Value` array.
pub const Closure = extern struct {
    tag: Tag = .closure,
    func_index: u32,
    upvalue_count: u32,
    name_ptr: [*]const u8,
    name_len: usize,

    pub const trailing_offset: usize = std.mem.alignForward(usize, @sizeOf(Closure), @alignOf(*Value));
    pub const alloc_align: std.mem.Alignment = std.mem.Alignment.of(Closure).max(.of(*Value));

    pub fn nameSlice(self: *const Closure) []const u8 {
        return self.name_ptr[0..self.name_len];
    }

    pub fn alloc(gc: Gc, name: []const u8, func_index: u32, upvalue_count: u32) Gc.Error!*Value {
        const bytes = trailing_offset + @as(usize, upvalue_count) * @sizeOf(*Value);
        const val = try gc.alloc(bytes, alloc_align);
        const hdr = val.heapAs(Closure);
        hdr.* = .{
            .func_index = func_index,
            .upvalue_count = 0, // Incremented as each upvalue is attached for OOM safety.
            .name_ptr = name.ptr,
            .name_len = name.len,
        };
        return val;
    }

    pub fn upvalues(val: *const Value) []*Value {
        std.debug.assert(tagOf(val) == .closure);
        const hdr = val.heapAs(Closure);
        if (hdr.upvalue_count == 0) return &.{};
        const base: [*]u8 = @ptrCast(val.heapData().?);
        const ptr: [*]*Value = @ptrCast(@alignCast(base + trailing_offset));
        return ptr[0..hdr.upvalue_count];
    }

    /// Appends one captured upvalue to the closure's trailing array and registers
    /// the GC edge `closure -> upvalue`.
    pub fn pushUpvalue(gc: Gc, closure_val: *Value, uv_val: *Value) Gc.Error!void {
        std.debug.assert(tagOf(closure_val) == .closure);
        try gc.ref(closure_val, uv_val);
        const hdr = closure_val.heapAs(Closure);
        const base: [*]u8 = @ptrCast(closure_val.heapData().?);
        const ptr: [*]*Value = @ptrCast(@alignCast(base + trailing_offset));
        ptr[hdr.upvalue_count] = uv_val;
        hdr.upvalue_count += 1;
    }
};

/// Captured variable cell: points into the live register stack while open, or
/// owns its captured value directly once closed.
pub const Upvalue = extern struct {
    tag: Tag = .upvalue,
    is_open: bool = true,
    open_slot: usize = 0,
    closed: RawSlot = .nil,
    next_open: ?*Value = null,

    pub fn allocOpen(gc: Gc, stack_slot: usize) Gc.Error!*Value {
        const val = try gc.create(Upvalue);
        val.heapAs(Upvalue).* = .{
            .is_open = true,
            .open_slot = stack_slot,
        };
        return val;
    }
};

/// Runtime class (used for both built-in types and user-defined Lox classes).
pub const Class = extern struct {
    tag: Tag = .class,
    name_ptr: [*]const u8,
    name_len: usize,
    superclass: ?*Value = null,
    methods: ?*Value = null,

    pub fn nameSlice(self: *const Class) []const u8 {
        return self.name_ptr[0..self.name_len];
    }

    pub fn alloc(gc: Gc, name: []const u8, superclass: ?*Value) Gc.Error!*Value {
        const val = try gc.create(Class);
        errdefer gc.deref(null, val);
        val.heapAs(Class).* = .{
            .name_ptr = name.ptr,
            .name_len = name.len,
            .superclass = null,
            .methods = null,
        };
        if (superclass) |sc| {
            try gc.ref(val, sc);
            val.heapAs(Class).superclass = sc;
        }
        return val;
    }

    /// Walks the class and its superclass chain to resolve `message`.
    pub fn lookupMethod(start_class: *Value, message: Symbol) ?*Value {
        var cur: ?*Value = start_class;
        while (cur) |cls_val| {
            const cls = cls_val.heapAs(Class);
            if (GcTable.get(cls.methods, message)) |slot| {
                return slot.heap;
            }
            cur = cls.superclass;
        }
        return null;
    }
};

/// Instance of a `Class` (including built-in modules like `System`).
pub const Instance = extern struct {
    tag: Tag = .instance,
    class: *Value,
    fields: ?*Value = null,

    pub fn alloc(gc: Gc, class_val: *Value) Gc.Error!*Value {
        const val = try gc.create(Instance);
        errdefer gc.deref(null, val);
        val.heapAs(Instance).* = .{
            .class = class_val,
            .fields = null,
        };
        try gc.ref(val, class_val);
        return val;
    }
};

/// Method bound to a specific receiver (`obj.method` or `System.print`).
pub const BoundMethod = extern struct {
    tag: Tag = .bound_method,
    receiver: RawSlot,
    method: *Value,

    pub fn alloc(gc: Gc, receiver: Slot, method: *Value) Gc.Error!*Value {
        const val = try gc.create(BoundMethod);
        errdefer gc.deref(null, val);
        val.heapAs(BoundMethod).* = .{
            .receiver = RawSlot.fromSlot(receiver),
            .method = method,
        };
        if (receiver == .heap) try gc.ref(val, receiver.heap);
        try gc.ref(val, method);
        return val;
    }
};

/// Type-erased native method pointer stored in `NativeMethod`.
/// Concrete signature is owned by `Machine`: `fn (*Machine, Slot, []const Slot) Error!Slot`.
pub const NativeMethod = extern struct {
    tag: Tag = .native_method,
    func: *const anyopaque,

    pub fn alloc(gc: Gc, func: *const anyopaque) Gc.Error!*Value {
        const val = try gc.create(NativeMethod);
        val.heapAs(NativeMethod).* = .{ .func = func };
        return val;
    }
};

/// Open-addressing linear-probing hash table (`Symbol -> Slot`) stored inside a
/// single GC `.object` allocation.
///
/// Strong GC edges to `.heap` entry values are owned directly by the enclosing
/// object (`owner`, e.g. `Class` or `Instance`), so table growth simply copies
/// raw slots without churning GC edges and remains atomic on OOM.
pub const GcTable = extern struct {
    pub const Entry = extern struct {
        occupied: bool = false,
        key: Symbol = 0,
        value: RawSlot = .nil,
    };

    tag: Tag = .table,
    count: u32 = 0,
    capacity: u32 = 0,

    pub const entries_offset: usize = std.mem.alignForward(usize, @sizeOf(GcTable), @alignOf(Entry));
    pub const alloc_align: std.mem.Alignment = std.mem.Alignment.of(GcTable).max(.of(Entry));

    fn allocBacking(gc: Gc, capacity: u32) Gc.Error!*Value {
        std.debug.assert(capacity > 0 and std.math.isPowerOfTwo(capacity));
        const bytes = entries_offset + @as(usize, capacity) * @sizeOf(Entry);
        const val = try gc.alloc(bytes, alloc_align);
        val.heapAs(GcTable).* = .{
            .count = 0,
            .capacity = capacity,
        };
        for (entriesSlice(val)) |*e| e.* = .{};
        return val;
    }

    fn entriesSlice(table_val: *const Value) []Entry {
        std.debug.assert(tagOf(table_val) == .table);
        const hdr = table_val.heapAs(GcTable);
        if (hdr.capacity == 0) return &.{};
        const base: [*]u8 = @ptrCast(table_val.heapData().?);
        const ptr: [*]Entry = @ptrCast(@alignCast(base + entries_offset));
        return ptr[0..hdr.capacity];
    }

    fn hashSymbol(key: Symbol) u32 {
        // Knuth multiplicative mix for dense sequential symbol IDs.
        return key *% 2654435761;
    }

    fn findSlot(entries: []Entry, key: Symbol) *Entry {
        const mask = entries.len - 1;
        var idx: usize = hashSymbol(key) & mask;
        while (true) : (idx = (idx + 1) & mask) {
            const entry = &entries[idx];
            if (!entry.occupied or entry.key == key) return entry;
        }
    }

    pub fn get(table_opt: ?*Value, key: Symbol) ?Slot {
        const table_val = table_opt orelse return null;
        const entries = entriesSlice(table_val);
        if (entries.len == 0) return null;
        const entry = findSlot(entries, key);
        if (!entry.occupied) return null;
        return entry.value.toSlot();
    }

    pub fn put(gc: Gc, owner: *Value, table_slot: *?*Value, key: Symbol, value: Slot) Gc.Error!void {
        // Ensure capacity (load factor <= 0.75) BEFORE mutating entry edges.
        const need_grow = if (table_slot.*) |tv| blk: {
            const hdr = tv.heapAs(GcTable);
            break :blk (hdr.count + 1) * 4 > hdr.capacity * 3;
        } else true;

        if (need_grow) {
            const new_cap: u32 = if (table_slot.*) |tv| tv.heapAs(GcTable).capacity * 2 else 8;
            const new_table = try allocBacking(gc, new_cap);
            errdefer gc.deref(null, new_table);

            const new_entries = entriesSlice(new_table);
            if (table_slot.*) |old_table| {
                var copied: u32 = 0;
                for (entriesSlice(old_table)) |entry| {
                    if (!entry.occupied) continue;
                    const dst = findSlot(new_entries, entry.key);
                    dst.* = entry;
                    copied += 1;
                }
                new_table.heapAs(GcTable).count = copied;
            }

            try gc.ref(owner, new_table);
            gc.deref(null, new_table);
            if (table_slot.*) |old_table| {
                gc.deref(owner, old_table);
            }
            table_slot.* = new_table;
        }

        const table_val = table_slot.*.?;
        const entry = findSlot(entriesSlice(table_val), key);
        const old_val: ?Slot = if (entry.occupied) entry.value.toSlot() else null;

        // Retain new value before releasing old value so self-overwrite stays safe under RC.
        if (value == .heap) try gc.ref(owner, value.heap);
        if (old_val) |ov| {
            if (ov == .heap) gc.deref(owner, ov.heap);
        } else {
            table_val.heapAs(GcTable).count += 1;
        }

        entry.occupied = true;
        entry.key = key;
        entry.value = RawSlot.fromSlot(value);
    }
};

comptime {
    std.debug.assert(@offsetOf(Closure, "tag") == 0);
    std.debug.assert(@offsetOf(Upvalue, "tag") == 0);
    std.debug.assert(@offsetOf(Class, "tag") == 0);
    std.debug.assert(@offsetOf(Instance, "tag") == 0);
    std.debug.assert(@offsetOf(BoundMethod, "tag") == 0);
    std.debug.assert(@offsetOf(NativeMethod, "tag") == 0);
    std.debug.assert(@offsetOf(GcTable, "tag") == 0);
}

const testing = std.testing;
const Refcount = @import("../gc/Refcount.zig");
const Tracing = @import("../gc/Tracing.zig");

test "GcTable grows, updates, overwrites, and releases owned values cleanly on both collectors" {
    const run = struct {
        fn check(gc: Gc) !void {
            const cls = try Class.alloc(gc, "TestClass", null);
            try gc.ref(gc.root, cls);
            gc.deref(null, cls);

            const inst = try Instance.alloc(gc, cls);
            try gc.ref(gc.root, inst);
            gc.deref(null, inst);

            // Insert enough entries to trigger multiple table resizes.
            for (0..32) |i| {
                const sym: Symbol = @intCast(i);
                var buf: [16]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "v{d}", .{i}) catch unreachable;
                const s = try gc.internString(text);
                try GcTable.put(gc, inst, &inst.heapAs(Instance).fields, sym, .{ .heap = s });
                gc.deref(null, s);
            }

            // Overwrite existing entry with same value (self-overwrite) and new value.
            const s0 = GcTable.get(inst.heapAs(Instance).fields, 0).?;
            try GcTable.put(gc, inst, &inst.heapAs(Instance).fields, 0, s0);
            try GcTable.put(gc, inst, &inst.heapAs(Instance).fields, 0, .{ .number = 99 });
            try testing.expectEqual(@as(f64, 99), GcTable.get(inst.heapAs(Instance).fields, 0).?.number);
            try testing.expectEqualStrings("v31", GcTable.get(inst.heapAs(Instance).fields, 31).?.heap.stringBytes());

            gc.deref(gc.root, inst);
            gc.deref(gc.root, cls);
            try gc.collect();
        }
    }.check;

    var rc = Refcount.init(testing.allocator);
    defer rc.deinit();
    try run(rc.gc());
    try testing.expectEqual(@as(usize, 0), rc.live_objects);

    var tr = Tracing.init(testing.allocator, .{ .initial_threshold = 64 });
    defer tr.deinit();
    try run(tr.gc());
    try testing.expectEqual(@as(usize, 0), tr.live_objects);
}

test "Closure handles both zero and multiple aligned upvalues" {
    var rc = Refcount.init(testing.allocator);
    defer rc.deinit();
    const gc = rc.gc();

    const empty = try Closure.alloc(gc, "empty", 0, 0);
    try testing.expectEqual(@as(usize, 0), Closure.upvalues(empty).len);
    gc.deref(null, empty);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);

    const cl = try Closure.alloc(gc, "cl", 1, 2);
    const uv0 = try Upvalue.allocOpen(gc, 3);
    const uv1 = try Upvalue.allocOpen(gc, 5);
    try Closure.pushUpvalue(gc, cl, uv0);
    try Closure.pushUpvalue(gc, cl, uv1);
    gc.deref(null, uv0);
    gc.deref(null, uv1);

    const uvs = Closure.upvalues(cl);
    try testing.expectEqual(@as(usize, 2), uvs.len);
    try testing.expect(uvs[0] == uv0);
    try testing.expect(uvs[1] == uv1);

    gc.deref(null, cl);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
}
