//! Runtime value representations: ergonomic tagged union (`Value`) for VM
//! registers/operations and C-ABI stable `extern struct` (`RawValue`) for
//! embedding in heap objects and crossing the JIT boundary.

const std = @import("std");
const GcObject = @import("gc_object.zig").GcObject;

/// Ergonomic runtime value stored in VM registers, constants, and native APIs.
pub const Value = union(enum) {
    nil,
    boolean: bool,
    integer: i64,
    number: f64,
    symbol: u32,
    heap: *GcObject,

    pub fn isTruthy(self: Value) bool {
        return switch (self) {
            .nil => false,
            .boolean => |b| b,
            .integer, .number, .symbol, .heap => true,
        };
    }

    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .nil => true,
            .boolean => |v| v == b.boolean,
            .integer => |v| v == b.integer,
            .number => |v| v == b.number,
            .symbol => |v| v == b.symbol,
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

/// ABI-stable value representation for embedding inside `extern struct` heap
/// objects (`Upvalue`, `BoundMethod`, `GcTable.Entry`) and crossing the C-ABI
/// JIT boundary (`Trace.JitExecCtx`).
pub const RawValue = extern struct {
    pub const Kind = enum(u8) {
        nil,
        boolean,
        integer,
        number,
        symbol,
        heap,
    };

    pub const Data = extern union {
        boolean: bool,
        integer: i64,
        number: f64,
        symbol: u32,
        heap: ?*GcObject,
    };

    kind: Kind = .nil,
    data: Data = .{ .number = 0 },

    pub const nil: RawValue = .{};

    pub fn fromValue(val: Value) RawValue {
        return switch (val) {
            .nil => .nil,
            .boolean => |b| .{ .kind = .boolean, .data = .{ .boolean = b } },
            .integer => |i| .{ .kind = .integer, .data = .{ .integer = i } },
            .number => |n| .{ .kind = .number, .data = .{ .number = n } },
            .symbol => |s| .{ .kind = .symbol, .data = .{ .symbol = s } },
            .heap => |o| .{ .kind = .heap, .data = .{ .heap = o } },
        };
    }

    pub fn toValue(self: RawValue) Value {
        return switch (self.kind) {
            .nil => .nil,
            .boolean => .{ .boolean = self.data.boolean },
            .integer => .{ .integer = self.data.integer },
            .number => .{ .number = self.data.number },
            .symbol => .{ .symbol = self.data.symbol },
            .heap => .{ .heap = self.data.heap.? },
        };
    }
};

test "RawValue keeps compact 16-byte C-ABI layout" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(RawValue));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(RawValue));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(RawValue, "kind"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(RawValue, "data"));
}

test "Value and RawValue round-trip all variants including exact f64 and i64 bit patterns" {
    try std.testing.expectEqual(Value.nil, RawValue.fromValue(.nil).toValue());
    try std.testing.expectEqual(Value{ .boolean = false }, RawValue.fromValue(.{ .boolean = false }).toValue());
    try std.testing.expectEqual(Value{ .boolean = true }, RawValue.fromValue(.{ .boolean = true }).toValue());
    try std.testing.expectEqual(Value{ .symbol = 42 }, RawValue.fromValue(.{ .symbol = 42 }).toValue());

    const ints = [_]i64{ 0, -1, 42, std.math.minInt(i64), std.math.maxInt(i64) };
    for (ints) |n| {
        const raw = RawValue.fromValue(.{ .integer = n });
        try std.testing.expectEqual(n, raw.toValue().integer);
    }

    const patterns = [_]u64{ @bitCast(@as(f64, -42.5)), 0x8000000000000000, 0x7ff8000000000123 };
    for (patterns) |bits| {
        const raw = RawValue.fromValue(.{ .number = @bitCast(bits) });
        try std.testing.expectEqual(bits, @as(u64, @bitCast(raw.toValue().number)));
    }

    var buf = "abc".*;
    var obj = GcObject.init(.string, buf.len, .@"1", &buf);
    const raw_heap = RawValue.fromValue(.{ .heap = &obj });
    try std.testing.expect(raw_heap.toValue().heap == &obj);
}

test "Value truthiness and strict equality handle primitives, strings, and object identity" {
    try std.testing.expect(!(@as(Value, .nil)).isTruthy());
    try std.testing.expect(!(Value{ .boolean = false }).isTruthy());
    try std.testing.expect((Value{ .boolean = true }).isTruthy());
    try std.testing.expect((Value{ .integer = 0 }).isTruthy());
    try std.testing.expect((Value{ .number = 0 }).isTruthy());
    try std.testing.expect((Value{ .symbol = 0 }).isTruthy());

    try std.testing.expect(Value.eql(.{ .integer = 42 }, .{ .integer = 42 }));
    try std.testing.expect(!Value.eql(.{ .integer = 42 }, .{ .integer = 43 }));
    try std.testing.expect(!Value.eql(.{ .integer = 1 }, .{ .number = 1.0 }));
    try std.testing.expect(!Value.eql(.{ .number = 1.0 }, .{ .integer = 1 }));
    try std.testing.expect(!Value.eql(.{ .integer = 0 }, .{ .number = -0.0 }));

    var s1_bytes = "lox".*;
    var s2_bytes = "lox".*;
    var s1 = GcObject.init(.string, s1_bytes.len, .@"1", &s1_bytes);
    var s2 = GcObject.init(.string, s2_bytes.len, .@"1", &s2_bytes);
    try std.testing.expect(Value.eql(.{ .heap = &s1 }, .{ .heap = &s2 }));

    var a_payload: u64 = 1;
    var b_payload: u64 = 1;
    var o1 = GcObject.init(.object, @sizeOf(u64), .of(u64), &a_payload);
    var o2 = GcObject.init(.object, @sizeOf(u64), .of(u64), &b_payload);
    try std.testing.expect(Value.eql(.{ .heap = &o1 }, .{ .heap = &o1 }));
    try std.testing.expect(!Value.eql(.{ .heap = &o1 }, .{ .heap = &o2 }));
    try std.testing.expect((Value{ .heap = &o1 }).isTruthy());
}
