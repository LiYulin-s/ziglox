//! Public interface to runtime values, GC-managed heap objects, and the collector contract.

const impl = @import("value/value.zig");

pub const Gc = @import("value/Gc.zig");
pub const GcObject = @import("value/gc_object.zig").GcObject;
pub const StringPool = @import("value/StringPool.zig");
pub const Value = impl.Value;
pub const RawValue = impl.RawValue;
