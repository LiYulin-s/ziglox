//! GC-managed VM heap object layouts.
//!
//! Every `.object` value allocated by the VM starts with `tag: Tag` at byte
//! offset 0 (enforced by `extern struct` layouts). All dynamic storage —
//! closure upvalue arrays and `GcTable` hash buckets — lives in GC allocations
//! so both `Refcount` and `Tracing` reclaim every byte without finalizers.

const std = @import("std");
const bytecode = @import("../bytecode.zig");
const value_mod = @import("../value.zig");
const Gc = value_mod.Gc;

pub const Symbol = bytecode.Symbol;
pub const GcObject = value_mod.GcObject;
pub const Value = value_mod.Value;
pub const RawValue = value_mod.RawValue;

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

pub fn tagOf(obj: *const GcObject) Tag {
    std.debug.assert(obj.head.kind == .object);
    return @as(*const Tag, @ptrCast(@alignCast(obj.data().?))).*;
}

/// Function closure with an inline trailing `[upvalue_count]*GcObject` array.
pub const Closure = extern struct {
    tag: Tag = .closure,
    unit_id: u32,
    func_index: u32,
    upvalue_count: u32,
    name: Symbol,

    pub const trailing_offset: usize = std.mem.alignForward(usize, @sizeOf(Closure), @alignOf(*GcObject));
    pub const alloc_align: std.mem.Alignment = std.mem.Alignment.of(Closure).max(.of(*GcObject));

    pub fn alloc(gc: Gc, name: Symbol, unit_id: u32, func_index: u32, upvalue_count: u32) Gc.Error!*GcObject {
        const bytes = trailing_offset + @as(usize, upvalue_count) * @sizeOf(*GcObject);
        const obj = try gc.alloc(bytes, alloc_align);
        const hdr = obj.as(Closure);
        hdr.* = .{
            .unit_id = unit_id,
            .func_index = func_index,
            .upvalue_count = 0, // Incremented as each upvalue is attached for OOM safety.
            .name = name,
        };
        return obj;
    }

    pub fn upvalues(obj: *const GcObject) []*GcObject {
        std.debug.assert(tagOf(obj) == .closure);
        const hdr = obj.as(Closure);
        if (hdr.upvalue_count == 0) return &.{};
        const base: [*]u8 = @ptrCast(obj.data().?);
        const ptr: [*]*GcObject = @ptrCast(@alignCast(base + trailing_offset));
        return ptr[0..hdr.upvalue_count];
    }

    /// Appends one captured upvalue to the closure's trailing array and registers
    /// the GC edge `closure -> upvalue`.
    pub fn pushUpvalue(gc: Gc, closure_obj: *GcObject, uv_obj: *GcObject) Gc.Error!void {
        std.debug.assert(tagOf(closure_obj) == .closure);
        try gc.ref(closure_obj, uv_obj);
        const hdr = closure_obj.as(Closure);
        const base: [*]u8 = @ptrCast(closure_obj.data().?);
        const ptr: [*]*GcObject = @ptrCast(@alignCast(base + trailing_offset));
        ptr[hdr.upvalue_count] = uv_obj;
        hdr.upvalue_count += 1;
    }
};

/// Captured variable cell: points into the live register stack while open, or
/// owns its captured value directly once closed.
pub const Upvalue = extern struct {
    tag: Tag = .upvalue,
    is_open: bool = true,
    open_slot: usize = 0,
    closed: RawValue = .nil,
    next_open: ?*GcObject = null,

    pub fn allocOpen(gc: Gc, stack_slot: usize) Gc.Error!*GcObject {
        const obj = try gc.create(Upvalue);
        obj.as(Upvalue).* = .{
            .is_open = true,
            .open_slot = stack_slot,
        };
        return obj;
    }
};

/// Runtime class (used for both built-in types and user-defined Lox classes).
pub const Class = extern struct {
    tag: Tag = .class,
    name: Symbol,
    superclass: ?*GcObject = null,
    methods: ?*GcObject = null,

    pub fn alloc(gc: Gc, name: Symbol, superclass: ?*GcObject) Gc.Error!*GcObject {
        const obj = try gc.create(Class);
        errdefer gc.deref(null, obj);
        obj.as(Class).* = .{
            .name = name,
            .superclass = null,
            .methods = null,
        };
        if (superclass) |sc| {
            try gc.ref(obj, sc);
            obj.as(Class).superclass = sc;
        }
        return obj;
    }

    /// Walks the class and its superclass chain to resolve `message`.
    pub fn lookupMethod(start_class: *GcObject, message: Symbol) ?*GcObject {
        var cur: ?*GcObject = start_class;
        while (cur) |cls_obj| {
            const cls = cls_obj.as(Class);
            if (GcTable.get(cls.methods, message)) |val| {
                return val.heap;
            }
            cur = cls.superclass;
        }
        return null;
    }
};

/// Instance of a `Class` (including built-in modules like `System`).
pub const Instance = extern struct {
    tag: Tag = .instance,
    class: *GcObject,
    fields: ?*GcObject = null,

    pub fn alloc(gc: Gc, class_obj: *GcObject) Gc.Error!*GcObject {
        const obj = try gc.create(Instance);
        errdefer gc.deref(null, obj);
        obj.as(Instance).* = .{
            .class = class_obj,
            .fields = null,
        };
        try gc.ref(obj, class_obj);
        return obj;
    }
};

/// Method bound to a specific receiver (`obj.method` or `System.print`).
pub const BoundMethod = extern struct {
    tag: Tag = .bound_method,
    receiver: RawValue,
    method: *GcObject,

    pub fn alloc(gc: Gc, receiver: Value, method: *GcObject) Gc.Error!*GcObject {
        const obj = try gc.create(BoundMethod);
        errdefer gc.deref(null, obj);
        obj.as(BoundMethod).* = .{
            .receiver = RawValue.fromValue(receiver),
            .method = method,
        };
        if (receiver == .heap) try gc.ref(obj, receiver.heap);
        try gc.ref(obj, method);
        return obj;
    }
};

/// Type-erased native method pointer stored in `NativeMethod`.
/// Concrete signature is owned by `Machine`: `fn (*Machine, Value, []const Value) Error!Value`.
pub const NativeMethod = extern struct {
    tag: Tag = .native_method,
    func: *const anyopaque,

    pub fn alloc(gc: Gc, func: *const anyopaque) Gc.Error!*GcObject {
        const obj = try gc.create(NativeMethod);
        obj.as(NativeMethod).* = .{ .func = func };
        return obj;
    }
};

/// Open-addressing linear-probing hash table (`Symbol -> Value`) stored inside a
/// single GC `.object` allocation.
///
/// Strong GC edges to `.heap` entry values are owned directly by the enclosing
/// object (`owner`, e.g. `Class` or `Instance`), so table growth simply copies
/// raw values without churning GC edges and remains atomic on OOM.
pub const GcTable = extern struct {
    pub const Entry = extern struct {
        occupied: bool = false,
        key: Symbol = 0,
        value: RawValue = .nil,
    };

    tag: Tag = .table,
    count: u32 = 0,
    capacity: u32 = 0,

    pub const entries_offset: usize = std.mem.alignForward(usize, @sizeOf(GcTable), @alignOf(Entry));
    pub const alloc_align: std.mem.Alignment = std.mem.Alignment.of(GcTable).max(.of(Entry));

    fn allocBacking(gc: Gc, capacity: u32) Gc.Error!*GcObject {
        std.debug.assert(capacity > 0 and std.math.isPowerOfTwo(capacity));
        const bytes = entries_offset + @as(usize, capacity) * @sizeOf(Entry);
        const obj = try gc.alloc(bytes, alloc_align);
        obj.as(GcTable).* = .{
            .count = 0,
            .capacity = capacity,
        };
        for (entriesSlice(obj)) |*e| e.* = .{};
        return obj;
    }

    fn entriesSlice(table_obj: *const GcObject) []Entry {
        std.debug.assert(tagOf(table_obj) == .table);
        const hdr = table_obj.as(GcTable);
        if (hdr.capacity == 0) return &.{};
        const base: [*]u8 = @ptrCast(table_obj.data().?);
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

    pub fn get(table_opt: ?*GcObject, key: Symbol) ?Value {
        const table_obj = table_opt orelse return null;
        const entries = entriesSlice(table_obj);
        if (entries.len == 0) return null;
        const entry = findSlot(entries, key);
        if (!entry.occupied) return null;
        return entry.value.toValue();
    }

    pub fn put(gc: Gc, owner: *GcObject, table_slot: *?*GcObject, key: Symbol, value: Value) Gc.Error!void {
        // Ensure capacity (load factor <= 0.75) BEFORE mutating entry edges.
        const need_grow = if (table_slot.*) |tv| blk: {
            const hdr = tv.as(GcTable);
            break :blk (hdr.count + 1) * 4 > hdr.capacity * 3;
        } else true;

        if (need_grow) {
            const new_cap: u32 = if (table_slot.*) |tv| tv.as(GcTable).capacity * 2 else 8;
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
                new_table.as(GcTable).count = copied;
            }

            try gc.ref(owner, new_table);
            gc.deref(null, new_table);
            if (table_slot.*) |old_table| {
                gc.deref(owner, old_table);
            }
            table_slot.* = new_table;
        }

        const table_obj = table_slot.*.?;
        const entry = findSlot(entriesSlice(table_obj), key);
        const old_val: ?Value = if (entry.occupied) entry.value.toValue() else null;

        // Retain new value before releasing old value so self-overwrite stays safe under RC.
        if (value == .heap) try gc.ref(owner, value.heap);
        if (old_val) |ov| {
            if (ov == .heap) gc.deref(owner, ov.heap);
        } else {
            table_obj.as(GcTable).count += 1;
        }

        entry.occupied = true;
        entry.key = key;
        entry.value = RawValue.fromValue(value);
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
            const cls = try Class.alloc(gc, 0, null);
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
                try GcTable.put(gc, inst, &inst.as(Instance).fields, sym, .{ .heap = s });
                gc.deref(null, s);
            }

            // Overwrite existing entry with same value (self-overwrite) and new value.
            const s0 = GcTable.get(inst.as(Instance).fields, 0).?;
            try GcTable.put(gc, inst, &inst.as(Instance).fields, 0, s0);
            try GcTable.put(gc, inst, &inst.as(Instance).fields, 0, .{ .number = 99 });
            try testing.expectEqual(@as(f64, 99), GcTable.get(inst.as(Instance).fields, 0).?.number);
            try testing.expectEqualStrings("v31", GcTable.get(inst.as(Instance).fields, 31).?.heap.stringBytes());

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

    const empty = try Closure.alloc(gc, 0, 0, 0, 0);
    try testing.expectEqual(@as(usize, 0), Closure.upvalues(empty).len);
    gc.deref(null, empty);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);

    const cl = try Closure.alloc(gc, 1, 2, 1, 2);
    const uv0 = try Upvalue.allocOpen(gc, 3);
    const uv1 = try Upvalue.allocOpen(gc, 5);
    try Closure.pushUpvalue(gc, cl, uv0);
    try Closure.pushUpvalue(gc, cl, uv1);
    gc.deref(null, uv0);
    gc.deref(null, uv1);

    try testing.expectEqual(@as(u32, 2), cl.as(Closure).unit_id);

    const uvs = Closure.upvalues(cl);
    try testing.expectEqual(@as(usize, 2), uvs.len);
    try testing.expect(uvs[0] == uv0);
    try testing.expect(uvs[1] == uv1);

    gc.deref(null, cl);
    try testing.expectEqual(@as(usize, 0), rc.live_objects);
}
