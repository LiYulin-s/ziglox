//! Smalltalk-style message-sending register virtual machine for `ziglox`.
//!
//! Every runtime value belongs to a GC-managed `Class` inheriting from `Object`.
//! Operators, calls, property accesses, and built-in module invocations (`System`)
//! all execute through unified message dispatch (`send` / `send_super`), accelerated
//! by side-channel overload chains (`Trace`) and GC-free JIT block injection points.

const std = @import("std");
const builtin = @import("builtin");
const bytecode = @import("../bytecode.zig");
const Symbols = @import("../Symbols.zig");
const Gc = @import("../value/Gc.zig");
const Value = @import("../value/Value.zig");
const Frame = @import("Frame.zig");
const Trace = @import("Trace.zig");
const obj = @import("object.zig");

const Bytecode = bytecode.Bytecode;
const Compiler = bytecode.Compiler;
const Symbol = bytecode.Symbol;
const Slot = obj.Slot;
const RawSlot = obj.RawSlot;
const Closure = obj.Closure;
const Upvalue = obj.Upvalue;
const Class = obj.Class;
const Instance = obj.Instance;
const BoundMethod = obj.BoundMethod;
const NativeMethod = obj.NativeMethod;
const GcTable = obj.GcTable;

const Machine = @This();

const builtin_count: u32 = @typeInfo(Symbols.Builtin).@"enum".field_names.len;

pub const Error = error{
    UndefinedVariable,
    UndefinedProperty,
    InvalidOperand,
    NotCallable,
    ArityMismatch,
    SuperclassMustBeClass,
    StackOverflow,
} || Gc.Error;

/// Output sink used by `System.show` / global `print`.
pub const Output = struct {
    ctx: ?*anyopaque = null,
    writeFn: *const fn (ctx: ?*anyopaque, bytes: []const u8) std.mem.Allocator.Error!void = discardWrite,

    pub const discard: Output = .{};

    pub const Buffer = struct {
        gpa: std.mem.Allocator,
        bytes: std.ArrayList(u8) = .empty,

        pub fn init(gpa: std.mem.Allocator) Buffer {
            return .{ .gpa = gpa };
        }

        pub fn deinit(self: *Buffer) void {
            self.bytes.deinit(self.gpa);
        }

        pub fn slice(self: *const Buffer) []const u8 {
            return self.bytes.items;
        }

        pub fn output(self: *Buffer) Output {
            return .{ .ctx = self, .writeFn = writeBuffer };
        }

        fn writeBuffer(ctx: ?*anyopaque, bytes: []const u8) std.mem.Allocator.Error!void {
            const self: *Buffer = @ptrCast(@alignCast(ctx.?));
            try self.bytes.appendSlice(self.gpa, bytes);
        }
    };

    pub fn write(self: Output, bytes: []const u8) std.mem.Allocator.Error!void {
        return self.writeFn(self.ctx, bytes);
    }

    fn discardWrite(_: ?*anyopaque, _: []const u8) std.mem.Allocator.Error!void {}
};

/// Monotonic clock source used by `System.clock` / global `clock`.
pub const Clock = struct {
    ctx: ?*anyopaque = null,
    nowFn: *const fn (ctx: ?*anyopaque) f64 = defaultNow,

    pub const default: Clock = .{};

    pub fn now(self: Clock) f64 {
        return self.nowFn(self.ctx);
    }

    fn defaultNow(_: ?*anyopaque) f64 {
        if (builtin.os.tag == .linux) {
            var ts: std.os.linux.timespec = undefined;
            _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
            return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1_000_000_000.0;
        }
        return 0;
    }
};

pub const Options = struct {
    output: Output = .discard,
    clock: Clock = .default,
    max_frames: usize = 256,
    enable_trace: bool = true,
    trace_options: Trace.Options = .{},
};

/// Native method signature. Returned `.heap` values transfer 1 caller-owned RC reference.
const NativeFn = *const fn (vm: *Machine, receiver: Slot, args: []const Slot) Error!Slot;

/// Pre-decoded per-run selector entry mapping compiler `Symbol` IDs to VM-internal IDs.
const SelectorKind = enum(u8) { plain, getter, setter };
const ResolvedSymbol = struct {
    kind: SelectorKind,
    /// VM-internal ID for the full spelling (for globals and plain selectors).
    id: u32,
    /// VM-internal ID with leading `.` or `=` stripped (for field/method lookup).
    bare_id: u32,
};

gpa: std.mem.Allocator,
gc: Gc,
output: Output,
clock: Clock,
max_frames: usize,
enable_trace: bool,
trace_options: Trace.Options,
/// Incremented on every `define_method`; guards cached overload chains and JIT blocks.
class_epoch: u32 = 0,

regs: std.ArrayList(Slot) = .empty,
frames: std.ArrayList(Frame) = .empty,
globals: std.AutoHashMapUnmanaged(u32, Slot) = .empty,
/// VM-owned name interning table (`gpa`-backed) so compiler `Symbols` stays read-only.
names: std.StringHashMapUnmanaged(u32) = .empty,
owned_name_bytes: std.ArrayList([]u8) = .empty,
next_name_id: u32 = builtin_count,
open_upvalues: ?*Value = null,

// Cached well-known VM-internal selector IDs.
sym_call: u32,
sym_init: u32,
sym_print: u32,
sym_show: u32,
sym_clock: u32,
sym_system: u32,

// Built-in Smalltalk-style class hierarchy & System module (all rooted via `gc.root`).
object_class: *Value,
nil_class: *Value,
boolean_class: *Value,
number_class: *Value,
string_class: *Value,
class_class: *Value,
closure_class: *Value,
bound_method_class: *Value,
native_method_class: *Value,
system_class: *Value,
system_module: *Value,

pub fn init(gpa: std.mem.Allocator, gc: Gc, options: Options) Error!Machine {
    const object_class = try allocRootedClass(gc, "Object", null);
    errdefer gc.deref(gc.root, object_class);
    const nil_class = try allocRootedClass(gc, "Nil", object_class);
    errdefer gc.deref(gc.root, nil_class);
    const boolean_class = try allocRootedClass(gc, "Boolean", object_class);
    errdefer gc.deref(gc.root, boolean_class);
    const number_class = try allocRootedClass(gc, "Number", object_class);
    errdefer gc.deref(gc.root, number_class);
    const string_class = try allocRootedClass(gc, "String", object_class);
    errdefer gc.deref(gc.root, string_class);
    const class_class = try allocRootedClass(gc, "Class", object_class);
    errdefer gc.deref(gc.root, class_class);
    const closure_class = try allocRootedClass(gc, "Closure", object_class);
    errdefer gc.deref(gc.root, closure_class);
    const bound_method_class = try allocRootedClass(gc, "BoundMethod", object_class);
    errdefer gc.deref(gc.root, bound_method_class);
    const native_method_class = try allocRootedClass(gc, "NativeMethod", object_class);
    errdefer gc.deref(gc.root, native_method_class);
    const system_class = try allocRootedClass(gc, "System", object_class);
    errdefer gc.deref(gc.root, system_class);

    const system_module = try Instance.alloc(gc, system_class);
    errdefer gc.deref(null, system_module);
    try gc.ref(gc.root, system_module);
    gc.deref(null, system_module);

    var self: Machine = .{
        .gpa = gpa,
        .gc = gc,
        .output = options.output,
        .clock = options.clock,
        .max_frames = options.max_frames,
        .enable_trace = options.enable_trace,
        .trace_options = options.trace_options,
        .sym_call = 0,
        .sym_init = 0,
        .sym_print = 0,
        .sym_show = 0,
        .sym_clock = 0,
        .sym_system = 0,
        .object_class = object_class,
        .nil_class = nil_class,
        .boolean_class = boolean_class,
        .number_class = number_class,
        .string_class = string_class,
        .class_class = class_class,
        .closure_class = closure_class,
        .bound_method_class = bound_method_class,
        .native_method_class = native_method_class,
        .system_class = system_class,
        .system_module = system_module,
    };
    errdefer self.deinit();

    self.sym_call = try self.internName("call");
    self.sym_init = try self.internName("init");
    self.sym_print = try self.internName("print");
    self.sym_show = try self.internName("show");
    self.sym_clock = try self.internName("clock");
    self.sym_system = try self.internName("System");

    // Object methods (inherited by all built-in and user classes).
    _ = try self.defineNativeMethod(self.object_class, builtinSym(.not), nativeObjectNot);
    _ = try self.defineNativeMethod(self.object_class, builtinSym(.equal), nativeObjectEqual);
    _ = try self.defineNativeMethod(self.object_class, builtinSym(.not_equal), nativeObjectNotEqual);

    // Number methods.
    _ = try self.defineNativeMethod(self.number_class, builtinSym(.negate), nativeNumberNegate);
    _ = try self.defineNativeMethod(self.number_class, builtinSym(.add), nativeNumberAdd);
    _ = try self.defineNativeMethod(self.number_class, builtinSym(.subtract), nativeNumberSubtract);
    _ = try self.defineNativeMethod(self.number_class, builtinSym(.multiply), nativeNumberMultiply);
    _ = try self.defineNativeMethod(self.number_class, builtinSym(.divide), nativeNumberDivide);
    _ = try self.defineNativeMethod(self.number_class, builtinSym(.greater), nativeNumberGreater);
    _ = try self.defineNativeMethod(self.number_class, builtinSym(.greater_equal), nativeNumberGreaterEqual);
    _ = try self.defineNativeMethod(self.number_class, builtinSym(.less), nativeNumberLess);
    _ = try self.defineNativeMethod(self.number_class, builtinSym(.less_equal), nativeNumberLessEqual);

    // String methods.
    _ = try self.defineNativeMethod(self.string_class, builtinSym(.add), nativeStringAdd);

    // System module methods (`System.show`, `System.clock`) + standard Lox globals (`print`, `clock`).
    const show_method = try self.defineNativeMethod(self.system_class, self.sym_show, nativeSystemShow);
    const clock_method = try self.defineNativeMethod(self.system_class, self.sym_clock, nativeSystemClock);

    try self.defineGlobal(self.sym_system, .{ .heap = self.system_module });

    const bound_print = try BoundMethod.alloc(self.gc, .{ .heap = self.system_module }, show_method);
    errdefer self.gc.deref(null, bound_print);
    try self.defineGlobal(self.sym_print, .{ .heap = bound_print });
    self.gc.deref(null, bound_print);

    const bound_clock = try BoundMethod.alloc(self.gc, .{ .heap = self.system_module }, clock_method);
    errdefer self.gc.deref(null, bound_clock);
    try self.defineGlobal(self.sym_clock, .{ .heap = bound_clock });
    self.gc.deref(null, bound_clock);

    return self;
}

pub fn deinit(self: *Machine) void {
    self.unwindExecution();

    var git = self.globals.valueIterator();
    while (git.next()) |slot| {
        if (slot.* == .heap) self.gc.deref(self.gc.root, slot.heap);
    }
    self.globals.deinit(self.gpa);
    self.names.deinit(self.gpa);
    for (self.owned_name_bytes.items) |buf| self.gpa.free(buf);
    self.owned_name_bytes.deinit(self.gpa);
    self.frames.deinit(self.gpa);
    self.regs.deinit(self.gpa);

    self.gc.deref(self.gc.root, self.system_module);
    self.gc.deref(self.gc.root, self.system_class);
    self.gc.deref(self.gc.root, self.native_method_class);
    self.gc.deref(self.gc.root, self.bound_method_class);
    self.gc.deref(self.gc.root, self.closure_class);
    self.gc.deref(self.gc.root, self.class_class);
    self.gc.deref(self.gc.root, self.string_class);
    self.gc.deref(self.gc.root, self.number_class);
    self.gc.deref(self.gc.root, self.boolean_class);
    self.gc.deref(self.gc.root, self.nil_class);
    self.gc.deref(self.gc.root, self.object_class);
}

fn internName(self: *Machine, bytes: []const u8) Gc.Error!u32 {
    if (self.names.get(bytes)) |existing| return existing;
    const owned = try self.gpa.dupe(u8, bytes);
    errdefer self.gpa.free(owned);
    try self.owned_name_bytes.append(self.gpa, owned);
    errdefer _ = self.owned_name_bytes.pop();
    const id = self.next_name_id;
    try self.names.put(self.gpa, owned, id);
    self.next_name_id += 1;
    return id;
}

fn internOwnedSlice(self: *Machine, bytes: []const u8) Gc.Error![]const u8 {
    if (self.names.getKey(bytes)) |key| return key;
    _ = try self.internName(bytes);
    return self.names.getKey(bytes).?;
}

fn allocRootedClass(gc: Gc, name: []const u8, superclass: ?*Value) Gc.Error!*Value {
    const cls = try Class.alloc(gc, name, superclass);
    errdefer gc.deref(null, cls);
    try gc.ref(gc.root, cls);
    gc.deref(null, cls);
    return cls;
}

fn defineNativeMethod(self: *Machine, class_val: *Value, selector: u32, func: NativeFn) Gc.Error!*Value {
    const nm = try NativeMethod.alloc(self.gc, @ptrCast(func));
    errdefer self.gc.deref(null, nm);
    try GcTable.put(self.gc, class_val, &class_val.heapAs(Class).methods, selector, .{ .heap = nm });
    self.gc.deref(null, nm);
    return nm;
}

fn builtinSym(b: Symbols.Builtin) u32 {
    return @backingInt(b);
}

fn defineGlobal(self: *Machine, name: u32, value: Slot) Gc.Error!void {
    const entry = try self.globals.getOrPut(self.gpa, name);
    if (value == .heap) try self.gc.ref(self.gc.root, value.heap);
    if (entry.found_existing) {
        if (entry.value_ptr.* == .heap) self.gc.deref(self.gc.root, entry.value_ptr.heap);
    }
    entry.value_ptr.* = value;
}

fn setGlobal(self: *Machine, name: u32, value: Slot) Error!void {
    const entry = self.globals.getEntry(name) orelse return error.UndefinedVariable;
    if (value == .heap) try self.gc.ref(self.gc.root, value.heap);
    if (entry.value_ptr.* == .heap) self.gc.deref(self.gc.root, entry.value_ptr.heap);
    entry.value_ptr.* = value;
}

inline fn writeReg(self: *Machine, abs_idx: usize, value: Slot) Gc.Error!void {
    if (value == .heap) try self.gc.ref(self.gc.root, value.heap);
    const old = self.regs.items[abs_idx];
    if (old == .heap) self.gc.deref(self.gc.root, old.heap);
    self.regs.items[abs_idx] = value;
}

inline fn runSafepoint(self: *Machine) Gc.Error!void {
    const guard = try self.gc.safepoint();
    guard.deinit();
}

/// Releases all active frames, registers, and open upvalues (used on error unwind and `deinit`).
fn unwindExecution(self: *Machine) void {
    while (self.open_upvalues) |uv_val| {
        const uv = uv_val.heapAs(Upvalue);
        const next = uv.next_open;
        uv.next_open = null;
        uv.is_open = false;
        self.open_upvalues = next;
        self.gc.deref(self.gc.root, uv_val);
    }
    for (self.regs.items) |slot| {
        if (slot == .heap) self.gc.deref(self.gc.root, slot.heap);
    }
    self.regs.clearRetainingCapacity();
    self.frames.clearRetainingCapacity();
}

/// Executes a compiled script artifact using its read-only `symbols` table.
pub fn run(self: *Machine, artifact: *const Compiler.Artifact, symbols: *const Symbols) Error!Slot {
    if (self.enable_trace) {
        var trace = try Trace.init(self.gpa, self.gc, artifact, self.trace_options);
        defer trace.deinit();
        return self.runWithTrace(artifact, symbols, &trace);
    }
    return self.runWithTrace(artifact, symbols, null);
}

/// Executes a compiled script artifact with an optional caller-owned `Trace`
/// instance (enabling overload-chain fast paths, hotspot profiling, and JIT hooks).
pub fn runWithTrace(
    self: *Machine,
    artifact: *const Compiler.Artifact,
    symbols: *const Symbols,
    trace: ?*Trace,
) Error!Slot {
    // 1. Pre-translate compiler Symbol IDs into VM-internal IDs for O(1) dispatch.
    const sym_count = symbols.count();
    const sym_map = try self.gpa.alloc(ResolvedSymbol, sym_count);
    defer self.gpa.free(sym_map);
    for (0..sym_count) |i| {
        const s: Symbol = @intCast(i);
        if (s < builtin_count) {
            sym_map[i] = .{ .kind = .plain, .id = s, .bare_id = s };
            continue;
        }
        const spelling = symbols.spelling(s);
        if (spelling.len > 0 and spelling[0] == Symbols.getter_prefix[0]) {
            const bare_id = try self.internName(spelling[1..]);
            const full_id = try self.internName(spelling);
            sym_map[i] = .{ .kind = .getter, .id = full_id, .bare_id = bare_id };
        } else if (spelling.len > 0 and spelling[0] == Symbols.setter_prefix[0]) {
            const bare_id = try self.internName(spelling[1..]);
            const full_id = try self.internName(spelling);
            sym_map[i] = .{ .kind = .setter, .id = full_id, .bare_id = bare_id };
        } else {
            const id = try self.internName(spelling);
            sym_map[i] = .{ .kind = .plain, .id = id, .bare_id = id };
        }
    }

    // 2. Pre-compute register window sizes for all nested functions.
    const func_regs = try self.gpa.alloc(usize, artifact.functions.len);
    defer self.gpa.free(func_regs);
    for (artifact.functions, 0..) |f, i| {
        func_regs[i] = Frame.maxRegisterCount(f.code, f.arity + 1);
    }

    // 3. Materialize constants (interning and rooting string literals).
    const constants = try self.gpa.alloc(Slot, artifact.constants.len);
    const raw_consts = try self.gpa.alloc(RawSlot, artifact.constants.len);
    var materialized: usize = 0;
    defer {
        for (constants[0..materialized]) |slot| {
            if (slot == .heap) self.gc.deref(self.gc.root, slot.heap);
        }
        self.gpa.free(raw_consts);
        self.gpa.free(constants);
    }
    for (artifact.constants, 0..) |c, i| {
        constants[i] = switch (c) {
            .nil => .nil,
            .boolean => |b| .{ .boolean = b },
            .number => |n| .{ .number = n },
            .string => |bytes| blk: {
                const s = try self.gc.internString(bytes);
                errdefer self.gc.deref(null, s);
                try self.gc.ref(self.gc.root, s);
                self.gc.deref(null, s);
                break :blk .{ .heap = s };
            },
        };
        raw_consts[i] = RawSlot.fromSlot(constants[i]);
        materialized = i + 1;
    }

    // 4. Push top-level script frame.
    errdefer self.unwindExecution();
    const script_regs = Frame.maxRegisterCount(artifact.code, 1);
    try self.pushFrame(.{
        .code = artifact.code,
        .func_id = 0,
        .base = 0,
        .reg_count = script_regs,
        .closure = null,
        .return_dst = null,
    });
    if (trace) |t| t.recordFuncCall(0);

    // 5. Main dispatch loop.
    while (self.frames.items.len > 0) {
        const frame_idx = self.frames.items.len - 1;
        const frame = &self.frames.items[frame_idx];
        const op = frame.code[frame.ip];
        const cur_ip = frame.ip;
        const func_id = frame.func_id;
        frame.ip += 1;
        const base = frame.base;

        switch (op) {
            .load_const => |lc| {
                try self.writeReg(base + lc.dst, constants[lc.index]);
            },
            .move => |m| {
                try self.writeReg(base + m.dst, self.regs.items[base + m.src]);
            },
            .jump => |target| {
                self.frames.items[frame_idx].ip = target;
                if (target <= cur_ip) {
                    if (trace) |t| t.recordBackedge(func_id, target);
                    try self.runSafepoint();
                }
            },
            .jump_if_false => |j| {
                if (!self.regs.items[base + j.cond].isTruthy()) {
                    self.frames.items[frame_idx].ip = j.target;
                    if (j.target <= cur_ip) {
                        if (trace) |t| t.recordBackedge(func_id, j.target);
                        try self.runSafepoint();
                    }
                }
            },
            .get_global => |g| {
                const val = self.globals.get(sym_map[g.name].id) orelse return error.UndefinedVariable;
                try self.writeReg(base + g.dst, val);
            },
            .define_global => |g| {
                try self.defineGlobal(sym_map[g.name].id, self.regs.items[base + g.src]);
            },
            .set_global => |g| {
                try self.setGlobal(sym_map[g.name].id, self.regs.items[base + g.src]);
            },
            .get_upvalue => |u| {
                const uv_val = Closure.upvalues(frame.closure.?)[u.index];
                const uv = uv_val.heapAs(Upvalue);
                const val = if (uv.is_open) self.regs.items[uv.open_slot] else uv.closed.toSlot();
                try self.writeReg(base + u.dst, val);
            },
            .set_upvalue => |u| {
                const uv_val = Closure.upvalues(frame.closure.?)[u.index];
                const uv = uv_val.heapAs(Upvalue);
                const val = self.regs.items[base + u.src];
                if (uv.is_open) {
                    try self.writeReg(uv.open_slot, val);
                } else {
                    const old = uv.closed.toSlot();
                    if (val == .heap) try self.gc.ref(uv_val, val.heap);
                    if (old == .heap) self.gc.deref(uv_val, old.heap);
                    uv.closed = RawSlot.fromSlot(val);
                }
            },
            .close_upvalues => |r| {
                try self.closeUpvalues(base + r);
            },
            .make_closure => |mc| {
                const func = artifact.functions[mc.function];
                const fn_name = try self.internOwnedSlice(func.name);
                const cl_val = try Closure.alloc(self.gc, fn_name, mc.function, @intCast(func.upvalues.len));
                errdefer self.gc.deref(null, cl_val);

                for (func.upvalues) |desc| {
                    const uv_val = if (desc.parent_local)
                        try self.captureUpvalue(base + desc.slot)
                    else
                        Closure.upvalues(self.frames.items[frame_idx].closure.?)[desc.slot];
                    try Closure.pushUpvalue(self.gc, cl_val, uv_val);
                }

                try self.writeReg(base + mc.dst, .{ .heap = cl_val });
                self.gc.deref(null, cl_val);
            },
            .make_class => |mc| {
                var super_val: *Value = self.object_class;
                if (mc.superclass) |sc_reg| {
                    const sc_slot = self.regs.items[base + sc_reg];
                    if (sc_slot != .heap or sc_slot.heap.head.kind != .object or obj.tagOf(sc_slot.heap) != .class) {
                        return error.SuperclassMustBeClass;
                    }
                    super_val = sc_slot.heap;
                }
                const class_name = try self.internOwnedSlice(symbols.spelling(mc.name));
                const cls_val = try Class.alloc(self.gc, class_name, super_val);
                errdefer self.gc.deref(null, cls_val);
                try self.writeReg(base + mc.dst, .{ .heap = cls_val });
                self.gc.deref(null, cls_val);
            },
            .define_method => |dm| {
                const cls_val = self.regs.items[base + dm.class].heap;
                const closure_slot = self.regs.items[base + dm.closure];
                try GcTable.put(self.gc, cls_val, &cls_val.heapAs(Class).methods, sym_map[dm.message].bare_id, closure_slot);
                self.class_epoch +%= 1;
            },
            .send => |s| {
                try self.runSafepoint();
                const receiver = self.regs.items[base + s.base];
                const selector = sym_map[s.message];
                const site = if (trace) |t| t.siteAt(func_id, cur_ip) else null;

                if (site) |st| {
                    if (st.jit_stub) |stub| {
                        if (stub.meta.class_epoch == self.class_epoch and
                            try self.tryInvokeJitBlock(stub, frame_idx, raw_consts))
                        {
                            continue;
                        }
                    }
                    if (try self.tryFastSend(
                        artifact,
                        func_regs,
                        raw_consts,
                        trace.?,
                        st,
                        base + s.dst,
                        receiver,
                        base + s.base + 1,
                        s.argc,
                        selector,
                    )) continue;
                }

                try self.execSend(
                    artifact,
                    func_regs,
                    raw_consts,
                    trace,
                    site,
                    base + s.dst,
                    receiver,
                    base + s.base + 1,
                    s.argc,
                    selector,
                );
            },
            .send_super => |ss| {
                try self.runSafepoint();
                const super_slot = self.regs.items[base + ss.start_class];
                if (super_slot != .heap or super_slot.heap.head.kind != .object or obj.tagOf(super_slot.heap) != .class) {
                    return error.SuperclassMustBeClass;
                }
                const selector = sym_map[ss.send.message];
                const receiver = self.regs.items[base + ss.send.base];
                const site = if (trace) |t| t.siteAt(func_id, cur_ip) else null;

                if (site) |st| {
                    if (trace.?.lookup(st, super_slot.heap, self.class_epoch, .any, null)) |entry| {
                        switch (entry.target) {
                            .closure => |cl_val| {
                                try self.pushClosureCall(
                                    artifact,
                                    func_regs,
                                    raw_consts,
                                    trace,
                                    base + ss.send.dst,
                                    receiver,
                                    cl_val,
                                    base + ss.send.base + 1,
                                    ss.send.argc,
                                );
                                continue;
                            },
                            .native_method => |fn_ptr| {
                                try self.invokeNativeFn(base + ss.send.dst, receiver, fn_ptr, base + ss.send.base + 1, ss.send.argc);
                                continue;
                            },
                            .method_getter => |m_val| {
                                const bound = try BoundMethod.alloc(self.gc, receiver, m_val);
                                errdefer self.gc.deref(null, bound);
                                try self.writeReg(base + ss.send.dst, .{ .heap = bound });
                                self.gc.deref(null, bound);
                                continue;
                            },
                            else => {},
                        }
                    }
                }

                const method_val = Class.lookupMethod(super_slot.heap, selector.bare_id) orelse
                    return error.UndefinedProperty;
                if (selector.kind == .getter) {
                    const bound = try BoundMethod.alloc(self.gc, receiver, method_val);
                    errdefer self.gc.deref(null, bound);
                    try self.writeReg(base + ss.send.dst, .{ .heap = bound });
                    self.gc.deref(null, bound);
                    if (site) |st| {
                        try trace.?.record(st, .{
                            .guard_class = super_slot.heap,
                            .class_epoch = self.class_epoch,
                            .target = .{ .method_getter = method_val },
                        });
                    }
                } else {
                    try self.invokeMethod(
                        artifact,
                        func_regs,
                        raw_consts,
                        trace,
                        base + ss.send.dst,
                        receiver,
                        method_val,
                        base + ss.send.base + 1,
                        ss.send.argc,
                    );
                    if (site) |st| {
                        const target: Trace.Target = switch (obj.tagOf(method_val)) {
                            .closure => .{ .closure = method_val },
                            .native_method => .{ .native_method = method_val.heapAs(NativeMethod).func },
                            else => unreachable,
                        };
                        try trace.?.record(st, .{
                            .guard_class = super_slot.heap,
                            .class_epoch = self.class_epoch,
                            .target = target,
                        });
                    }
                }
            },
            .ret => |r| {
                const result = self.regs.items[base + r];
                const return_dst = self.frames.items[frame_idx].return_dst;

                if (return_dst) |dst_abs| {
                    try self.writeReg(dst_abs, result);
                    self.popFrame();
                } else {
                    const ret_val = if (result == .heap) Slot.nil else result;
                    self.popFrame();
                    return ret_val;
                }
            },
        }
    }

    return .nil;
}

/// Executes an injected GC-free JIT block through the single C-ABI boundary.
/// Returns `true` if the block completed cleanly and updated `frame.ip`;
/// returns `false` on deopt/guard miss so the interpreter executes from `ctx.resume_pc`.
fn tryInvokeJitBlock(
    self: *Machine,
    block: Trace.JitBlock,
    frame_idx: usize,
    raw_consts: []const RawSlot,
) Error!bool {
    const frame = &self.frames.items[frame_idx];
    if (frame.reg_count > 64) return false;

    // Pre-check GC at block entry only when the block declares potential allocations.
    if (block.meta.approx_alloc_bytes > 0) {
        try self.runSafepoint();
    }

    var raw_regs: [64]RawSlot = undefined;
    const base = frame.base;
    const reg_count = frame.reg_count;
    for (0..reg_count) |i| {
        if ((block.meta.live_in_mask & (@as(u64, 1) << @intCast(i))) != 0) {
            raw_regs[i] = RawSlot.fromSlot(self.regs.items[base + i]);
        } else {
            raw_regs[i] = .nil;
        }
    }

    var ctx: Trace.JitExecCtx = .{
        .regs = &raw_regs,
        .consts = raw_consts.ptr,
        .resume_pc = @intCast(frame.ip),
        .exit_reason = .ok,
    };

    const code = block.entry(&ctx);
    const reason: Trace.ExitReason = @fromBackingInt(@intCast(code));

    // Sync live-out registers back to VM slots with proper GC root edges.
    for (0..reg_count) |i| {
        if ((block.meta.live_out_mask & (@as(u64, 1) << @intCast(i))) != 0) {
            try self.writeReg(base + i, raw_regs[i].toSlot());
        }
    }

    self.frames.items[frame_idx].ip = ctx.resume_pc;
    return reason == .ok;
}

fn pushFrame(self: *Machine, frame: Frame) Error!void {
    if (self.frames.items.len >= self.max_frames) return error.StackOverflow;
    const new_top = frame.base + frame.reg_count;
    try self.regs.ensureTotalCapacity(self.gpa, new_top);
    while (self.regs.items.len < new_top) {
        self.regs.appendAssumeCapacity(.nil);
    }
    try self.frames.append(self.gpa, frame);
}

fn popFrame(self: *Machine) void {
    const popped = self.frames.pop().?;
    const end = popped.base + popped.reg_count;
    for (self.regs.items[popped.base..end]) |slot| {
        if (slot == .heap) self.gc.deref(self.gc.root, slot.heap);
    }
    self.regs.shrinkRetainingCapacity(popped.base);
}

fn captureUpvalue(self: *Machine, stack_slot: usize) Gc.Error!*Value {
    var prev: ?*Value = null;
    var cur = self.open_upvalues;
    while (cur) |uv_val| {
        const uv = uv_val.heapAs(Upvalue);
        if (uv.open_slot == stack_slot) return uv_val;
        if (uv.open_slot < stack_slot) break;
        prev = uv_val;
        cur = uv.next_open;
    }

    const new_uv = try Upvalue.allocOpen(self.gc, stack_slot);
    errdefer self.gc.deref(null, new_uv);
    try self.gc.ref(self.gc.root, new_uv);
    self.gc.deref(null, new_uv);

    new_uv.heapAs(Upvalue).next_open = cur;
    if (prev) |p| {
        p.heapAs(Upvalue).next_open = new_uv;
    } else {
        self.open_upvalues = new_uv;
    }
    return new_uv;
}

fn closeUpvalues(self: *Machine, min_stack_slot: usize) Gc.Error!void {
    while (self.open_upvalues) |uv_val| {
        const uv = uv_val.heapAs(Upvalue);
        if (uv.open_slot < min_stack_slot) break;

        const captured = self.regs.items[uv.open_slot];
        if (captured == .heap) try self.gc.ref(uv_val, captured.heap);
        uv.closed = RawSlot.fromSlot(captured);
        uv.is_open = false;

        const next = uv.next_open;
        uv.next_open = null;
        self.open_upvalues = next;
        self.gc.deref(self.gc.root, uv_val);
    }
}

inline fn classOf(self: *const Machine, slot: Slot) *Value {
    return switch (slot) {
        .nil => self.nil_class,
        .boolean => self.boolean_class,
        .number => self.number_class,
        .heap => |v| switch (v.head.kind) {
            .string => self.string_class,
            .object => switch (obj.tagOf(v)) {
                .instance => v.heapAs(Instance).class,
                .class => self.class_class,
                .closure => self.closure_class,
                .bound_method => self.bound_method_class,
                .native_method => self.native_method_class,
                .upvalue, .table => unreachable,
            },
            .root, .nil, .boolean, .number => unreachable,
        },
    };
}

fn tryFastSend(
    self: *Machine,
    artifact: *const Compiler.Artifact,
    func_regs: []const usize,
    raw_consts: []const RawSlot,
    trace: *Trace,
    site: *Trace.CallSite,
    dst_abs: usize,
    receiver: Slot,
    args_start: usize,
    argc: usize,
    selector: ResolvedSymbol,
) Error!bool {
    if (site.len == 0) return false;

    // 1. Direct callable dispatch (`f(...)`, `Class(...)`, `bound(...)`).
    if (selector.kind == .plain and selector.bare_id == self.sym_call) {
        if (receiver != .heap or receiver.heap.head.kind != .object) return false;
        const recv_val = receiver.heap;
        switch (obj.tagOf(recv_val)) {
            .closure => {
                const fid = recv_val.heapAs(Closure).func_index;
                if (trace.lookup(site, self.closure_class, self.class_epoch, .any, fid)) |_| {
                    try self.pushClosureCall(artifact, func_regs, raw_consts, trace, dst_abs, receiver, recv_val, args_start, argc);
                    return true;
                }
            },
            .class => {
                if (trace.lookup(site, recv_val, self.class_epoch, .any, null)) |entry| {
                    if (entry.target == .constructor) {
                        const inst_val = try Instance.alloc(self.gc, recv_val);
                        errdefer self.gc.deref(null, inst_val);
                        if (entry.target.constructor.init_method) |init_m| {
                            try self.invokeMethod(artifact, func_regs, raw_consts, trace, dst_abs, .{ .heap = inst_val }, init_m, args_start, argc);
                            self.gc.deref(null, inst_val);
                            return true;
                        }
                        if (argc != 0) return error.ArityMismatch;
                        try self.writeReg(dst_abs, .{ .heap = inst_val });
                        self.gc.deref(null, inst_val);
                        return true;
                    }
                }
            },
            .bound_method => {
                const bm = recv_val.heapAs(BoundMethod);
                if (trace.lookup(site, bm.method, self.class_epoch, .any, null)) |entry| {
                    if (entry.target == .bound_target) {
                        try self.invokeMethod(artifact, func_regs, raw_consts, trace, dst_abs, bm.receiver.toSlot(), entry.target.bound_target, args_start, argc);
                        return true;
                    }
                }
            },
            else => {},
        }
        return false;
    }

    // 2. Property getters & setters on instances.
    if (selector.kind == .getter) {
        if (receiver == .heap and receiver.heap.head.kind == .object and obj.tagOf(receiver.heap) == .instance) {
            const inst = receiver.heap.heapAs(Instance);
            if (trace.lookup(site, inst.class, self.class_epoch, .any, null)) |entry| {
                switch (entry.target) {
                    .instance_field => {
                        if (GcTable.get(inst.fields, selector.bare_id)) |field_val| {
                            try self.writeReg(dst_abs, field_val);
                            return true;
                        }
                    },
                    .method_getter => |m_val| {
                        if (inst.fields == null or GcTable.get(inst.fields, selector.bare_id) == null) {
                            const bound = try BoundMethod.alloc(self.gc, receiver, m_val);
                            errdefer self.gc.deref(null, bound);
                            try self.writeReg(dst_abs, .{ .heap = bound });
                            self.gc.deref(null, bound);
                            return true;
                        }
                    },
                    else => {},
                }
            }
        }
        return false;
    }

    if (selector.kind == .setter) {
        if (receiver == .heap and receiver.heap.head.kind == .object and obj.tagOf(receiver.heap) == .instance) {
            const inst_val = receiver.heap;
            const inst = inst_val.heapAs(Instance);
            if (trace.lookup(site, inst.class, self.class_epoch, .any, null)) |entry| {
                if (entry.target == .instance_field) {
                    const val = self.regs.items[args_start];
                    try GcTable.put(self.gc, inst_val, &inst.fields, selector.bare_id, val);
                    try self.writeReg(dst_abs, val);
                    return true;
                }
            }
        }
        return false;
    }

    // 3. Plain operators and method sends.
    const guard_class = self.classOf(receiver);
    const arg0_kind: Trace.ArgKind = if (selector.bare_id < builtin_count and argc == 1)
        Trace.ArgKind.fromSlot(self.regs.items[args_start])
    else
        .any;

    if (trace.lookup(site, guard_class, self.class_epoch, arg0_kind, null)) |entry| {
        if (entry.is_instance_method) {
            const inst = receiver.heap.heapAs(Instance);
            if (inst.fields != null and GcTable.get(inst.fields, selector.bare_id) != null) {
                return false; // Instance field shadows class method.
            }
        }
        switch (entry.target) {
            .native_method => |fn_ptr| {
                try self.invokeNativeFn(dst_abs, receiver, fn_ptr, args_start, argc);
                return true;
            },
            .closure => |cl_val| {
                try self.pushClosureCall(artifact, func_regs, raw_consts, trace, dst_abs, receiver, cl_val, args_start, argc);
                return true;
            },
            else => {},
        }
    }
    return false;
}

fn execSend(
    self: *Machine,
    artifact: *const Compiler.Artifact,
    func_regs: []const usize,
    raw_consts: []const RawSlot,
    trace: ?*Trace,
    site: ?*Trace.CallSite,
    dst_abs: usize,
    receiver: Slot,
    args_start: usize,
    argc: usize,
    selector: ResolvedSymbol,
) Error!void {
    const is_instance = receiver == .heap and receiver.heap.head.kind == .object and obj.tagOf(receiver.heap) == .instance;

    // Instance property getter / setter / field-shadows-method rules.
    if (is_instance) {
        const inst_val = receiver.heap;
        const inst = inst_val.heapAs(Instance);

        switch (selector.kind) {
            .getter => {
                if (GcTable.get(inst.fields, selector.bare_id)) |field_val| {
                    try self.writeReg(dst_abs, field_val);
                    if (site) |st| {
                        try trace.?.record(st, .{
                            .guard_class = inst.class,
                            .class_epoch = self.class_epoch,
                            .target = .instance_field,
                        });
                    }
                    return;
                }
                if (Class.lookupMethod(inst.class, selector.bare_id)) |method_val| {
                    const bound = try BoundMethod.alloc(self.gc, receiver, method_val);
                    errdefer self.gc.deref(null, bound);
                    try self.writeReg(dst_abs, .{ .heap = bound });
                    self.gc.deref(null, bound);
                    if (site) |st| {
                        try trace.?.record(st, .{
                            .guard_class = inst.class,
                            .class_epoch = self.class_epoch,
                            .is_instance_method = true,
                            .target = .{ .method_getter = method_val },
                        });
                    }
                    return;
                }
                return error.UndefinedProperty;
            },
            .setter => {
                std.debug.assert(argc == 1);
                const val = self.regs.items[args_start];
                try GcTable.put(self.gc, inst_val, &inst.fields, selector.bare_id, val);
                try self.writeReg(dst_abs, val);
                if (site) |st| {
                    try trace.?.record(st, .{
                        .guard_class = inst.class,
                        .class_epoch = self.class_epoch,
                        .target = .instance_field,
                    });
                }
                return;
            },
            .plain => {
                // Fields shadow methods of the same name.
                if (GcTable.get(inst.fields, selector.bare_id)) |field_val| {
                    return self.execCall(artifact, func_regs, raw_consts, trace, null, dst_abs, field_val, args_start, argc);
                }
            },
        }
    } else switch (selector.kind) {
        .setter => return error.UndefinedProperty,
        .getter => {
            const cls = self.classOf(receiver);
            if (Class.lookupMethod(cls, selector.bare_id)) |method_val| {
                const bound = try BoundMethod.alloc(self.gc, receiver, method_val);
                errdefer self.gc.deref(null, bound);
                try self.writeReg(dst_abs, .{ .heap = bound });
                self.gc.deref(null, bound);
                return;
            }
            return error.UndefinedProperty;
        },
        .plain => {},
    }

    // Callable dispatch ("call").
    if (selector.bare_id == self.sym_call) {
        return self.execCall(artifact, func_regs, raw_consts, trace, site, dst_abs, receiver, args_start, argc);
    }

    // Standard Smalltalk class-hierarchy method lookup.
    const cls = self.classOf(receiver);
    if (Class.lookupMethod(cls, selector.bare_id)) |method_val| {
        const arg0_kind: Trace.ArgKind = if (selector.bare_id < builtin_count and argc == 1)
            Trace.ArgKind.fromSlot(self.regs.items[args_start])
        else
            .any;
        try self.invokeMethod(artifact, func_regs, raw_consts, trace, dst_abs, receiver, method_val, args_start, argc);
        if (site) |st| {
            const target: Trace.Target = switch (obj.tagOf(method_val)) {
                .closure => .{ .closure = method_val },
                .native_method => .{ .native_method = method_val.heapAs(NativeMethod).func },
                else => return,
            };
            try trace.?.record(st, .{
                .guard_class = cls,
                .class_epoch = self.class_epoch,
                .arg0_kind = arg0_kind,
                .is_instance_method = is_instance,
                .target = target,
            });
        }
        return;
    }

    if (selector.bare_id < builtin_count) return error.InvalidOperand;
    return error.UndefinedProperty;
}

fn execCall(
    self: *Machine,
    artifact: *const Compiler.Artifact,
    func_regs: []const usize,
    raw_consts: []const RawSlot,
    trace: ?*Trace,
    site: ?*Trace.CallSite,
    dst_abs: usize,
    callee: Slot,
    args_start: usize,
    argc: usize,
) Error!void {
    if (callee != .heap or callee.heap.head.kind != .object) return error.NotCallable;
    const callee_val = callee.heap;
    switch (obj.tagOf(callee_val)) {
        .closure => {
            const fid = callee_val.heapAs(Closure).func_index;
            try self.pushClosureCall(artifact, func_regs, raw_consts, trace, dst_abs, callee, callee_val, args_start, argc);
            if (site) |st| {
                try trace.?.record(st, .{
                    .guard_class = self.closure_class,
                    .class_epoch = self.class_epoch,
                    .target = .{ .closure_func = fid },
                });
            }
        },
        .bound_method => {
            const bm = callee_val.heapAs(BoundMethod);
            try self.invokeMethod(artifact, func_regs, raw_consts, trace, dst_abs, bm.receiver.toSlot(), bm.method, args_start, argc);
            if (site) |st| {
                try trace.?.record(st, .{
                    .guard_class = bm.method,
                    .class_epoch = self.class_epoch,
                    .target = .{ .bound_target = bm.method },
                });
            }
        },
        .native_method => {
            try self.invokeNative(dst_abs, .nil, callee_val, args_start, argc);
        },
        .class => {
            const inst_val = try Instance.alloc(self.gc, callee_val);
            errdefer self.gc.deref(null, inst_val);

            const init_method = Class.lookupMethod(callee_val, self.sym_init);
            if (init_method) |im| {
                try self.invokeMethod(
                    artifact,
                    func_regs,
                    raw_consts,
                    trace,
                    dst_abs,
                    .{ .heap = inst_val },
                    im,
                    args_start,
                    argc,
                );
                self.gc.deref(null, inst_val);
            } else {
                if (argc != 0) return error.ArityMismatch;
                try self.writeReg(dst_abs, .{ .heap = inst_val });
                self.gc.deref(null, inst_val);
            }
            if (site) |st| {
                try trace.?.record(st, .{
                    .guard_class = callee_val,
                    .class_epoch = self.class_epoch,
                    .target = .{ .constructor = .{ .init_method = init_method } },
                });
            }
        },
        .instance => {
            if (Class.lookupMethod(callee_val.heapAs(Instance).class, self.sym_call)) |call_method| {
                return self.invokeMethod(artifact, func_regs, raw_consts, trace, dst_abs, callee, call_method, args_start, argc);
            }
            return error.NotCallable;
        },
        .upvalue, .table => unreachable,
    }
}

fn invokeMethod(
    self: *Machine,
    artifact: *const Compiler.Artifact,
    func_regs: []const usize,
    raw_consts: []const RawSlot,
    trace: ?*Trace,
    dst_abs: usize,
    receiver: Slot,
    method_val: *Value,
    args_start: usize,
    argc: usize,
) Error!void {
    switch (obj.tagOf(method_val)) {
        .closure => return self.pushClosureCall(artifact, func_regs, raw_consts, trace, dst_abs, receiver, method_val, args_start, argc),
        .native_method => return self.invokeNative(dst_abs, receiver, method_val, args_start, argc),
        else => return error.NotCallable,
    }
}

fn pushClosureCall(
    self: *Machine,
    artifact: *const Compiler.Artifact,
    func_regs: []const usize,
    raw_consts: []const RawSlot,
    trace: ?*Trace,
    dst_abs: usize,
    receiver: Slot,
    closure_val: *Value,
    args_start: usize,
    argc: usize,
) Error!void {
    const cl = closure_val.heapAs(Closure);
    const func = artifact.functions[cl.func_index];
    if (argc != func.arity) return error.ArityMismatch;

    const func_id: u32 = cl.func_index + 1;
    if (trace) |t| t.recordFuncCall(func_id);

    const new_base = self.regs.items.len;
    const reg_count = func_regs[cl.func_index];
    try self.pushFrame(.{
        .code = func.code,
        .func_id = func_id,
        .base = new_base,
        .reg_count = reg_count,
        .closure = closure_val,
        .return_dst = dst_abs,
    });

    try self.writeReg(new_base, receiver);
    for (0..argc) |i| {
        const arg = self.regs.items[args_start + i];
        try self.writeReg(new_base + 1 + i, arg);
    }

    // Function-level GC-free JIT injection hook.
    if (trace) |t| {
        if (t.functionProfile(func_id).jit_block) |block| {
            if (block.meta.class_epoch == self.class_epoch) {
                _ = try self.tryInvokeJitBlock(block, self.frames.items.len - 1, raw_consts);
            }
        }
    }
}

inline fn invokeNative(
    self: *Machine,
    dst_abs: usize,
    receiver: Slot,
    native_val: *Value,
    args_start: usize,
    argc: usize,
) Error!void {
    return self.invokeNativeFn(dst_abs, receiver, native_val.heapAs(NativeMethod).func, args_start, argc);
}

inline fn invokeNativeFn(
    self: *Machine,
    dst_abs: usize,
    receiver: Slot,
    func_ptr: *const anyopaque,
    args_start: usize,
    argc: usize,
) Error!void {
    const func: NativeFn = @ptrCast(@alignCast(func_ptr));
    const args = self.regs.items[args_start .. args_start + argc];
    const result = try func(self, receiver, args);
    errdefer if (result == .heap) self.gc.deref(null, result.heap);
    try self.writeReg(dst_abs, result);
    if (result == .heap) self.gc.deref(null, result.heap);
}

// ============================================================================
// Built-in Smalltalk-style Native Methods
// ============================================================================

fn nativeObjectNot(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    if (args.len != 0) return error.ArityMismatch;
    return .{ .boolean = !receiver.isTruthy() };
}

fn nativeObjectEqual(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    if (args.len != 1) return error.ArityMismatch;
    return .{ .boolean = receiver.eql(args[0]) };
}

fn nativeObjectNotEqual(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    if (args.len != 1) return error.ArityMismatch;
    return .{ .boolean = !receiver.eql(args[0]) };
}

fn nativeNumberNegate(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    if (args.len != 0) return error.ArityMismatch;
    return .{ .number = -receiver.number };
}

fn expectNumberArg(args: []const Slot) Error!f64 {
    if (args.len != 1) return error.ArityMismatch;
    return switch (args[0]) {
        .number => |n| n,
        else => error.InvalidOperand,
    };
}

fn nativeNumberAdd(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    return .{ .number = receiver.number + try expectNumberArg(args) };
}

fn nativeNumberSubtract(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    return .{ .number = receiver.number - try expectNumberArg(args) };
}

fn nativeNumberMultiply(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    return .{ .number = receiver.number * try expectNumberArg(args) };
}

fn nativeNumberDivide(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    return .{ .number = receiver.number / try expectNumberArg(args) };
}

fn nativeNumberGreater(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    return .{ .boolean = receiver.number > try expectNumberArg(args) };
}

fn nativeNumberGreaterEqual(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    return .{ .boolean = receiver.number >= try expectNumberArg(args) };
}

fn nativeNumberLess(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    return .{ .boolean = receiver.number < try expectNumberArg(args) };
}

fn nativeNumberLessEqual(_: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    return .{ .boolean = receiver.number <= try expectNumberArg(args) };
}

fn nativeStringAdd(self: *Machine, receiver: Slot, args: []const Slot) Error!Slot {
    if (args.len != 1) return error.ArityMismatch;
    if (args[0] != .heap or args[0].heap.head.kind != .string) return error.InvalidOperand;

    const a = receiver.heap.stringBytes();
    const b = args[0].heap.stringBytes();
    const total = a.len + b.len;

    var stack_buf: [256]u8 = undefined;
    const combined = if (total <= stack_buf.len) blk: {
        @memcpy(stack_buf[0..a.len], a);
        @memcpy(stack_buf[a.len..total], b);
        break :blk stack_buf[0..total];
    } else blk: {
        const heap_buf = try self.gpa.alloc(u8, total);
        @memcpy(heap_buf[0..a.len], a);
        @memcpy(heap_buf[a.len..total], b);
        break :blk heap_buf;
    };
    defer if (total > stack_buf.len) self.gpa.free(combined);

    const interned = try self.gc.internString(combined);
    return .{ .heap = interned };
}

fn nativeSystemShow(self: *Machine, _: Slot, args: []const Slot) Error!Slot {
    if (args.len != 1) return error.ArityMismatch;
    try self.formatSlot(args[0]);
    try self.output.write("\n");
    return .nil;
}

fn nativeSystemClock(self: *Machine, _: Slot, args: []const Slot) Error!Slot {
    if (args.len != 0) return error.ArityMismatch;
    return .{ .number = self.clock.now() };
}

fn formatSlot(self: *Machine, slot: Slot) std.mem.Allocator.Error!void {
    switch (slot) {
        .nil => try self.output.write("nil"),
        .boolean => |b| try self.output.write(if (b) "true" else "false"),
        .number => |n| {
            var buf: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
            try self.output.write(text);
        },
        .heap => |v| switch (v.head.kind) {
            .string => try self.output.write(v.stringBytes()),
            .object => switch (obj.tagOf(v)) {
                .class => try self.output.write(v.heapAs(Class).nameSlice()),
                .instance => {
                    const cls = v.heapAs(Instance).class.heapAs(Class);
                    try self.output.write(cls.nameSlice());
                    try self.output.write(" instance");
                },
                .closure => {
                    try self.output.write("<fn ");
                    try self.output.write(v.heapAs(Closure).nameSlice());
                    try self.output.write(">");
                },
                .bound_method => try self.formatSlot(.{ .heap = v.heapAs(BoundMethod).method }),
                .native_method => try self.output.write("<native fn>"),
                .upvalue, .table => unreachable,
            },
            .root, .nil, .boolean, .number => unreachable,
        },
    }
}
