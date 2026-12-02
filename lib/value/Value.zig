const std = @import("std");
const Value = @This();

pub const Kind = enum(u8) {
    nil,
    boolean,
    number,
    symbol,
    root,
    string,
    object,

    pub fn isSimple(self: Kind) bool {
        return switch (self) {
            .nil, .boolean, .number, .symbol => true,
            .root, .string, .object => false,
        };
    }
};

/// 16-byte, 8-byte aligned value header.
/// `gc_flags` and `gc_word` belong exclusively to the GC backend.
/// `size` and `align_log2` describe the heap payload (0 for simple values).
pub const Header = extern struct {
    kind: Kind,
    /// Collector-owned inline flags (e.g. mark/color bits, state flags).
    gc_flags: u8 = 0,
    /// Log2 alignment of the heap payload (matching `std.mem.Alignment`).
    align_log2: u8 = 0,
    /// Reserved padding, kept zeroed.
    _pad: u8 = 0,
    /// Byte length of the heap payload (0 for simple values and empty payloads).
    size: u32 = 0,
    /// Collector-owned 64-bit inline word (e.g. refcount or backend metadata).
    gc_word: u64 = 0,

    pub fn isSimple(self: Header) bool {
        return self.kind.isSimple();
    }

    pub fn payloadAlignment(self: Header) std.mem.Alignment {
        return @fromBackingInt(@intCast(@as(std.math.Log2Int(usize), @intCast(self.align_log2))));
    }
};

pub const Data = extern union {
    boolean: bool,
    number: f64,
    symbol: u32,
    heap: ?*anyopaque,
};

head: Header,
data: Data = .{ .number = 0 },

pub const nil: Value = .{ .head = .{ .kind = .nil } };

pub fn isSimple(self: Value) bool {
    return self.head.isSimple();
}

pub fn boolean(value: bool) Value {
    return .{ .head = .{ .kind = .boolean }, .data = .{ .boolean = value } };
}

pub fn asBoolean(self: Value) bool {
    std.debug.assert(self.head.kind == .boolean);
    return self.data.boolean;
}

pub fn number(value: f64) Value {
    return .{ .head = .{ .kind = .number }, .data = .{ .number = value } };
}

pub fn asNumber(self: Value) f64 {
    std.debug.assert(self.head.kind == .number);
    return self.data.number;
}

pub fn symbol(id: u32) Value {
    return .{ .head = .{ .kind = .symbol }, .data = .{ .symbol = id } };
}

pub fn asSymbol(self: Value) u32 {
    std.debug.assert(self.head.kind == .symbol);
    return self.data.symbol;
}

pub fn initHeap(kind: Kind, size: u32, alignment: std.mem.Alignment, data: ?*anyopaque) Value {
    std.debug.assert(!kind.isSimple());
    std.debug.assert(size == 0 or data != null);
    return .{
        .head = .{
            .kind = kind,
            .align_log2 = @backingInt(alignment),
            .size = size,
        },
        .data = .{ .heap = data },
    };
}

pub fn heapData(self: *const Value) ?*anyopaque {
    std.debug.assert(!self.head.isSimple());
    return self.data.heap;
}

pub fn heapBytes(self: *const Value) []u8 {
    std.debug.assert(!self.head.isSimple());
    if (self.head.size == 0) return &.{};
    const bytes: [*]u8 = @ptrCast(self.data.heap.?);
    return bytes[0..self.head.size];
}

pub fn heapAs(self: *const Value, comptime T: type) *T {
    comptime std.debug.assert(@sizeOf(T) > 0);
    std.debug.assert(!self.head.isSimple());
    std.debug.assert(self.head.size >= @sizeOf(T));
    std.debug.assert(self.head.payloadAlignment().compare(.gte, .of(T)));
    return @ptrCast(@alignCast(self.data.heap.?));
}

/// For runtime strings, the payload is exactly size immutable bytes.
pub fn stringBytes(self: *const Value) []const u8 {
    std.debug.assert(self.head.kind == .string);
    if (self.head.size == 0) return &.{};
    const bytes: [*]const u8 = @ptrCast(self.data.heap.?);
    return bytes[0..self.head.size];
}

test "header and value layout stay compact with 8-byte alignment" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Header));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(Header));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(Value));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(Value));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Header, "gc_word"));
}

test "nil and booleans do not touch size or GC header fields" {
    var slot = Value.nil;
    try std.testing.expect(slot.isSimple() and slot.head.kind == .nil);
    try std.testing.expectEqual(@as(u32, 0), slot.head.size);

    slot = Value.boolean(false);
    try std.testing.expectEqual(@as(u32, 0), slot.head.size);
    slot.head.gc_flags = 0xff;
    slot.head.gc_word = std.math.maxInt(u64);
    const saved = slot;
    slot = Value.boolean(true);
    try std.testing.expectEqual(@as(u32, 0), slot.head.size);
    try std.testing.expect(!saved.asBoolean());
    try std.testing.expect(slot.asBoolean());
}

test "inline numbers preserve all f64 bits" {
    const patterns = [_]u64{ @bitCast(@as(f64, -42.5)), 0x8000000000000000, 0x7ff8000000000123 };
    for (patterns) |bits| {
        var value = Value.number(@bitCast(bits));
        try std.testing.expectEqual(@as(u8, 0), value.head.gc_flags);
        try std.testing.expectEqual(@as(u64, 0), value.head.gc_word);
        value.head.gc_flags = 0xa5;
        value.head.gc_word = ~bits;
        try std.testing.expectEqual(bits, @as(u64, @bitCast(value.asNumber())));
    }
}

test "heap values track alignment, allow null empty payloads, and keep GC fields independent" {
    var empty = Value.initHeap(.string, 0, .@"1", null);
    try std.testing.expect(!empty.isSimple());
    try std.testing.expectEqual(@as(?*anyopaque, null), empty.heapData());
    try std.testing.expectEqualStrings("", empty.stringBytes());
    try std.testing.expectEqual(@as(usize, 0), empty.heapBytes().len);

    var bytes = "lox".*;
    var str = Value.initHeap(.string, bytes.len, .@"1", &bytes);
    str.head.gc_flags = 0x5a;
    str.head.gc_word = std.math.maxInt(u64);
    try std.testing.expectEqualStrings("lox", str.stringBytes());
    try std.testing.expectEqual(std.mem.Alignment.@"1", str.head.payloadAlignment());

    const Pair = struct { a: u64, b: u64 };
    var pair: Pair = .{ .a = 11, .b = 29 };
    const obj = Value.initHeap(.object, @sizeOf(Pair), .of(Pair), &pair);
    try std.testing.expectEqual(@as(u64, 11), obj.heapAs(Pair).a);
    try std.testing.expectEqual(@as(u64, 29), obj.heapAs(Pair).b);
}
