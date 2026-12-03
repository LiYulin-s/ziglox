//! Call frame representation and register-window sizing for the register VM.

const std = @import("std");
const bytecode = @import("../bytecode.zig");
const GcObject = @import("../value.zig").GcObject;

const Bytecode = bytecode.Bytecode;
const Frame = @This();

/// Instruction stream for this frame (script or function body).
code: []const Bytecode,
/// Owning linked `Unit` identifier inside `Environment.units`.
unit_id: u32 = 0,
/// Function identifier inside `Trace` (`0` = script, `1 + i` = `unit.functions[i]`).
func_id: u32 = 0,
/// Program counter (index of the next instruction to execute).
ip: usize = 0,
/// Starting index of this frame's `R0` inside `Machine.regs`.
base: usize,
/// Number of register slots reserved for this frame.
reg_count: usize,
/// Executing closure (`null` for the top-level script frame).
/// Retained as a GC root by `Machine.pushFrame` and released on `popFrame` / `unwindTo`.
closure: ?*GcObject = null,
/// Absolute register index in the caller where `ret` stores its result (`null` for script frame).
return_dst: ?usize = null,

/// Computes the number of register slots required by `code` (at least `min_regs`).
pub fn maxRegisterCount(code: []const Bytecode, min_regs: usize) usize {
    var count: usize = @max(min_regs, 1);
    for (code) |op| {
        const hi: usize = switch (op) {
            .load_const => |x| @as(usize, x.dst) + 1,
            .move => |x| @max(@as(usize, x.dst), @as(usize, x.src)) + 1,
            .send => |s| @max(@as(usize, s.dst), @as(usize, s.base) + @as(usize, s.argc)) + 1,
            .send_super => |ss| @max(
                @max(@as(usize, ss.send.dst), @as(usize, ss.send.base) + @as(usize, ss.send.argc)),
                @as(usize, ss.start_class),
            ) + 1,
            .jump => 0,
            .jump_if_false => |x| @as(usize, x.cond) + 1,
            .ret => |r| @as(usize, r) + 1,
            .load_global_object => |dst| @as(usize, dst) + 1,
            .get_global => |x| @as(usize, x.dst) + 1,
            .define_global => |x| @as(usize, x.src) + 1,
            .set_global => |x| @as(usize, x.src) + 1,
            .get_upvalue => |x| @as(usize, x.dst) + 1,
            .set_upvalue => |x| @as(usize, x.src) + 1,
            .close_upvalues => |r| @as(usize, r) + 1,
            .make_closure => |x| @as(usize, x.dst) + 1,
            .make_class => |x| if (x.superclass) |sc|
                @max(@as(usize, x.dst), @as(usize, sc)) + 1
            else
                @as(usize, x.dst) + 1,
            .define_method => |x| @max(@as(usize, x.class), @as(usize, x.closure)) + 1,
        };
        if (hi > count) count = hi;
    }
    return count;
}

test "maxRegisterCount covers send argument windows and super start_class" {
    const code = [_]Bytecode{
        .{ .send = .{ .dst = 1, .base = 2, .message = 0, .argc = 3 } }, // touches R5
        .{ .send_super = .{
            .send = .{ .dst = 0, .base = 1, .message = 0, .argc = 2 },
            .start_class = 7,
        } }, // touches R7 -> needs 8 regs
    };
    try std.testing.expectEqual(@as(usize, 8), maxRegisterCount(&code, 1));
    try std.testing.expectEqual(@as(usize, 10), maxRegisterCount(&code, 10));
}
