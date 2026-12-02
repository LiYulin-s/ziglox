//! Per-collector weak index of runtime strings. Keys borrow the immutable bytes
//! of their `GcObject` payloads; neither insertion nor removal changes a reference count.

const std = @import("std");
const GcObject = @import("gc_object.zig").GcObject;
const StringPool = @This();

entries: std.StringHashMapUnmanaged(*GcObject) = .empty,

pub fn deinit(self: *StringPool, allocator: std.mem.Allocator) void {
    self.entries.deinit(allocator);
}

pub fn lookup(self: *const StringPool, bytes: []const u8) ?*GcObject {
    return self.entries.get(bytes);
}

/// Returns the canonical string object. The caller still owns an unused candidate on a hit or error.
pub fn intern(self: *StringPool, allocator: std.mem.Allocator, candidate: *GcObject) std.mem.Allocator.Error!*GcObject {
    const entry = try self.entries.getOrPut(allocator, candidate.stringBytes());
    if (!entry.found_existing) entry.value_ptr.* = candidate;
    return entry.value_ptr.*;
}

/// Called before the collector frees the string object or its bytes, including on final RC release.
pub fn remove(self: *StringPool, string: *const GcObject) void {
    const entry = self.entries.getEntry(string.stringBytes()) orelse return;
    if (entry.value_ptr.* == string) self.entries.removeByPtr(entry.key_ptr);
}

test "intern compares bytes, but eviction compares object identity" {
    var pool: StringPool = .{};
    defer pool.deinit(std.testing.allocator);

    var first_bytes = "a\x00b".*;
    var second_bytes = first_bytes;
    var first = GcObject.init(.string, first_bytes.len, .@"1", &first_bytes);
    var second = GcObject.init(.string, second_bytes.len, .@"1", &second_bytes);

    try std.testing.expect(try pool.intern(std.testing.allocator, &first) == &first);
    try std.testing.expect(try pool.intern(std.testing.allocator, &second) == &first);
    try std.testing.expect(pool.lookup("a") == null);
    pool.remove(&second);
    try std.testing.expect(pool.lookup(&second_bytes) == &first);
    pool.remove(&first);
    try std.testing.expect(pool.lookup(&second_bytes) == null);
    try std.testing.expect(try pool.intern(std.testing.allocator, &second) == &second);
    pool.remove(&second);
}

test "failed insertion leaves the pool empty and the candidate untouched" {
    var pool: StringPool = .{};
    defer pool.deinit(std.testing.allocator);

    var empty = GcObject.init(.string, 0, .@"1", null);
    try std.testing.expectError(error.OutOfMemory, pool.intern(std.testing.failing_allocator, &empty));
    try std.testing.expect(pool.lookup("") == null);
    try std.testing.expect(try pool.intern(std.testing.allocator, &empty) == &empty);
    pool.remove(&empty);
}
