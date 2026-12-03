//! By convention, root.zig is the root source file when making a package.
pub const bytecode = @import("bytecode.zig");
pub const gc = @import("gc.zig");
pub const parse = @import("parse.zig");
pub const Symbols = @import("Symbols.zig");
pub const value = @import("value.zig");
pub const Gc = value.Gc;
pub const GcObject = value.GcObject;
pub const Value = value.Value;
pub const RawValue = value.RawValue;
pub const vm = @import("vm.zig");

test {
    _ = @import("value/gc_object.zig");
    _ = @import("value/value.zig");
    _ = Gc;
    _ = Gc.StringPool;
    _ = gc;
    _ = gc.Refcount;
    _ = gc.Tracing;
    _ = vm;
    _ = vm.Environment;
    _ = vm.Machine;
    _ = vm.Unit;
    _ = vm.Frame;
    _ = vm.Trace;
    _ = vm.object;
    _ = @import("vm/tests.zig");
    _ = @import("vm/jit_tests.zig");
    _ = bytecode.Compiler;
    _ = @import("bytecode/tests.zig");
    _ = Symbols;
    _ = @import("parse/Parser.zig");
    _ = @import("parse/tests.zig");
    _ = @import("parse/Tokenizer.zig");
}
