//! By convention, root.zig is the root source file when making a package.
pub const bytecode = @import("bytecode.zig");
pub const gc = @import("gc.zig");
pub const parse = @import("parse.zig");
pub const Symbols = @import("Symbols.zig");
pub const Gc = @import("value/Gc.zig");
pub const Value = @import("value/Value.zig");
pub const vm = @import("vm.zig");

test {
    _ = Value;
    _ = Gc;
    _ = Gc.StringPool;
    _ = gc;
    _ = gc.Refcount;
    _ = gc.Tracing;
    _ = vm;
    _ = vm.Machine;
    _ = vm.Frame;
    _ = vm.Trace;
    _ = vm.object;
    _ = bytecode.Compiler;
    _ = Symbols;
    _ = @import("parse/Parser.zig");
    _ = @import("parse/Tokenizer.zig");
}
