//! Garbage collector implementations for `ziglox`.

pub const Refcount = @import("gc/Refcount.zig");
pub const Tracing = @import("gc/Tracing.zig");

const std = @import("std");
const Gc = @import("value/Gc.zig");
const Value = @import("value/Value.zig");

fn runSharedGcScenario(g: Gc) !void {
    var immediate = Value.number(42.5);
    try g.ref(g.root, &immediate);
    g.deref(g.root, &immediate);

    const Payload = struct { tag: u32, payload: u64 };
    const parent = try g.create(Payload);
    parent.heapAs(Payload).* = .{ .tag = 7, .payload = 99 };
    try g.ref(g.root, parent);
    g.deref(null, parent);

    const name = try g.internString("point");
    const same = try g.internString("point");
    try std.testing.expect(name == same);
    try g.ref(parent, name);
    g.deref(null, name);
    g.deref(null, same);

    const cloned = try g.copy(parent);
    try std.testing.expect(cloned != parent);
    try std.testing.expectEqual(@as(u32, 7), cloned.heapAs(Payload).tag);
    try std.testing.expectEqual(@as(u64, 99), cloned.heapAs(Payload).payload);
    try g.ref(g.root, cloned);
    g.deref(null, cloned);

    {
        const guard = try g.safepoint();
        defer guard.deinit();
        try std.testing.expect(g.lookupString("point") == name);
    }

    // Drop `parent`: `cloned` did not inherit `parent -> name`, so `"point"` becomes unreachable.
    g.deref(g.root, parent);
    try g.collect();
    try std.testing.expect(g.lookupString("point") == null);

    g.deref(g.root, cloned);
    try g.collect();
}

test "Refcount and Tracing satisfy the same Gc contract" {
    var rc = Refcount.init(std.testing.allocator);
    defer rc.deinit();
    try runSharedGcScenario(rc.gc());
    try std.testing.expectEqual(@as(usize, 0), rc.live_objects);
    try std.testing.expectEqual(@as(usize, 0), rc.bytes_allocated);

    var tr = Tracing.init(std.testing.allocator, .{ .initial_threshold = 64 });
    defer tr.deinit();
    try runSharedGcScenario(tr.gc());
    try std.testing.expectEqual(@as(usize, 0), tr.live_objects);
    try std.testing.expectEqual(@as(usize, 0), tr.bytes_allocated);
}
