//! Public interface to the `ziglox` register VM and runtime `Environment`.

pub const Environment = @import("vm/Environment.zig");
pub const Machine = @import("vm/Machine.zig");
pub const Unit = @import("vm/Unit.zig");
pub const Frame = @import("vm/Frame.zig");
pub const Symbols = @import("Symbols.zig");
pub const Symbol = Symbols.Symbol;
pub const Trace = @import("vm/Trace.zig");
pub const builtins = @import("vm/builtins.zig");
pub const dispatch = @import("vm/dispatch.zig");
pub const object = @import("vm/object.zig");
pub const Value = object.Value;
pub const RawValue = object.RawValue;
pub const Output = Environment.Output;
pub const Clock = Environment.Clock;
pub const Loader = Environment.Loader;

const std = @import("std");
const Gc = @import("value/Gc.zig");

pub const EvalOptions = struct {
    env: Environment.Options = .{},
    vm: Machine.Options = .{},
    origin_path: ?[]const u8 = null,
};

/// Compiles and runs a Lox `source` string on `gc`, returning the captured stdout
/// owned by `gpa`.
pub fn evalToOutput(
    gpa: std.mem.Allocator,
    gc: Gc,
    source: []const u8,
    options: EvalOptions,
) ![]u8 {
    var buf = Output.Buffer.init(gpa);
    errdefer buf.deinit();

    var env_opts = options.env;
    env_opts.output = buf.output();
    var env = try Environment.init(gpa, gc, env_opts);
    defer env.deinit();

    var vm = Machine.init(gpa, &env, options.vm);
    defer vm.deinit();

    try vm.eval(source, options.origin_path);
    return buf.bytes.toOwnedSlice(gpa);
}
