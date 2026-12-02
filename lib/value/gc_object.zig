//! GC-managed heap object header and payload descriptor.
//!
//! Every `GcObject` lives pinned inside a collector-owned node (so collectors can
//! recover their node metadata via `@fieldParentPtr`) and is always passed around
//! by pointer (`*GcObject`), never copied by value.

const std = @import("std");

pub const GcObject = extern struct {
    pub const Kind = enum(u8) {
        root,
        string,
        object,
    };

    /// 16-byte, 8-byte aligned GC object header.
    /// `gc_flags` and `gc_word` belong exclusively to the GC backend.
    /// `size` and `align_log2` describe the heap payload.
    pub const Header = extern struct {
        kind: Kind,
        /// Collector-owned inline flags (e.g. mark/color bits, state flags).
        gc_flags: u8 = 0,
        /// Log2 alignment of the heap payload (matching `std.mem.Alignment`).
        align_log2: u8 = 0,
        /// Reserved padding, kept zeroed.
        _pad: u8 = 0,
        /// Byte length of the heap payload (0 for root and empty payloads).
        size: u32 = 0,
        /// Collector-owned 64-bit inline word (e.g. refcount or backend metadata).
        gc_word: u64 = 0,

        pub fn payloadAlignment(self: Header) std.mem.Alignment {
            return @fromBackingInt(@intCast(@as(std.math.Log2Int(usize), @intCast(self.align_log2))));
        }
    };

    head: Header,
    payload: ?*anyopaque = null,

    pub fn init(kind: Kind, size: u32, alignment: std.mem.Alignment, payload: ?*anyopaque) GcObject {
        std.debug.assert(size == 0 or payload != null);
        return .{
            .head = .{
                .kind = kind,
                .align_log2 = @backingInt(alignment),
                .size = size,
            },
            .payload = payload,
        };
    }

    pub fn data(self: *const GcObject) ?*anyopaque {
        return self.payload;
    }

    pub fn bytes(self: *const GcObject) []u8 {
        if (self.head.size == 0) return &.{};
        const ptr: [*]u8 = @ptrCast(self.payload.?);
        return ptr[0..self.head.size];
    }

    pub fn as(self: *const GcObject, comptime T: type) *T {
        comptime std.debug.assert(@sizeOf(T) > 0);
        std.debug.assert(self.head.size >= @sizeOf(T));
        std.debug.assert(self.head.payloadAlignment().compare(.gte, .of(T)));
        return @ptrCast(@alignCast(self.payload.?));
    }

    /// For runtime strings, the payload is exactly `head.size` immutable bytes.
    pub fn stringBytes(self: *const GcObject) []const u8 {
        std.debug.assert(self.head.kind == .string);
        if (self.head.size == 0) return &.{};
        const ptr: [*]const u8 = @ptrCast(self.payload.?);
        return ptr[0..self.head.size];
    }
};

test "GcObject and Header maintain compact C-ABI layout with 8-byte alignment" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(GcObject.Header));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(GcObject.Header));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(GcObject.Header, "gc_word"));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(GcObject));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(GcObject));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(GcObject, "head"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(GcObject, "payload"));
}

test "GcObject tracks alignment, allows null empty payloads, and keeps GC fields independent" {
    var empty = GcObject.init(.string, 0, .@"1", null);
    try std.testing.expectEqual(@as(?*anyopaque, null), empty.data());
    try std.testing.expectEqualStrings("", empty.stringBytes());
    try std.testing.expectEqual(@as(usize, 0), empty.bytes().len);

    var str_buf = "lox".*;
    var str = GcObject.init(.string, str_buf.len, .@"1", &str_buf);
    str.head.gc_flags = 0x5a;
    str.head.gc_word = std.math.maxInt(u64);
    try std.testing.expectEqualStrings("lox", str.stringBytes());
    try std.testing.expectEqual(std.mem.Alignment.@"1", str.head.payloadAlignment());

    const Pair = struct { a: u64, b: u64 };
    var pair: Pair = .{ .a = 11, .b = 29 };
    const obj = GcObject.init(.object, @sizeOf(Pair), .of(Pair), &pair);
    try std.testing.expectEqual(@as(u64, 11), obj.as(Pair).a);
    try std.testing.expectEqual(@as(u64, 29), obj.as(Pair).b);
}
