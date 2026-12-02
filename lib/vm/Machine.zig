//! Pure, re-entrant Smalltalk-style message-sending register virtual machine.
//!
//! `Machine` owns only register/frame/upvalue execution state and borrows an
//! `*Environment` for the object world, symbol interning, loaded `Unit`s, and
//! host capabilities. Nested script executions (such as `import(path)`) push
//! frames onto the live stack and unwind strictly to their entry watermarks.

const std = @import("std");
const bytecode = @import("../bytecode.zig");
const Symbols = @import("../Symbols.zig");
const value_mod = @import("../value.zig");
const Environment = @import("Environment.zig");
const Frame = @import("Frame.zig");
const Trace = @import("Trace.zig");
const Unit = @import("Unit.zig");
const dispatch = @import("dispatch.zig");
const obj = @import("object.zig");

const Compiler = bytecode.Compiler;
const Gc = value_mod.Gc;
const GcObject = value_mod.GcObject;
const Value = value_mod.Value;
const RawValue = value_mod.RawValue;
const Closure = obj.Closure;
const Upvalue = obj.Upvalue;
const Class = obj.Class;
const Instance = obj.Instance;
const GcTable = obj.GcTable;

const Machine = @This();

pub const NativeFn = Environment.NativeFn;
pub const NativeMethodDef = Environment.NativeMethodDef;
pub const Output = Environment.Output;
pub const Clock = Environment.Clock;
pub const Loader = Environment.Loader;

pub const Error = error{
    UndefinedVariable,
    UndefinedProperty,
    InvalidOperand,
    DivisionByZero,
    NotCallable,
    ArityMismatch,
    SuperclassMustBeClass,
    StackOverflow,
    ImportError,
    CircularImport,
    EvalError,
} || Gc.Error;

pub const ExecSourceError = Error || Environment.SourceError;

pub const Options = struct {
    max_frames: usize = 256,
    enable_trace: bool = true,
    trace_options: Trace.Options = .{},
};

gpa: std.mem.Allocator,
env: *Environment,
options: Options,

regs: std.ArrayList(Value) = .empty,
frames: std.ArrayList(Frame) = .empty,
open_upvalues: ?*GcObject = null,

pub fn init(gpa: std.mem.Allocator, env: *Environment, options: Options) Machine {
    return .{
        .gpa = gpa,
        .env = env,
        .options = options,
    };
}

pub fn deinit(self: *Machine) void {
    self.unwindTo(0, 0);
    self.frames.deinit(self.gpa);
    self.regs.deinit(self.gpa);
}

/// Retains a borrowed `.heap` value as a caller-owned return value for a `NativeFn`
/// (e.g. returning `receiver` from a native `init` method or cached module).
pub fn retain(self: *Machine, val: Value) Gc.Error!Value {
    if (val == .heap) try self.env.gc.ref(null, val.heap);
    return val;
}

/// Compiles, links, and executes `source` in `self.env.global_object`.
/// When `origin_path` is provided, relative `import(...)` calls resolve against
/// its directory and self-imports of the entry file are detected as `CircularImport`.
pub fn eval(self: *Machine, source: []const u8, origin_path: ?[]const u8) ExecSourceError!void {
    const trace_opts: ?Trace.Options = if (self.options.enable_trace) self.options.trace_options else null;
    const unit = try self.env.compileSource(source, origin_path, self.env.global_object, trace_opts);
    return self.execEntryUnit(unit, origin_path);
}

/// Links and executes a pre-compiled `Artifact` + `Symbols` in `self.env.global_object`.
pub fn run(self: *Machine, artifact: *const Compiler.Artifact, symbols: *const Symbols) Error!void {
    return self.runArtifact(artifact, symbols, null);
}

/// Links and executes a pre-compiled `Artifact` with an optional `origin_path` for relative `import(...)`.
pub fn runArtifact(
    self: *Machine,
    artifact: *const Compiler.Artifact,
    symbols: *const Symbols,
    origin_path: ?[]const u8,
) Error!void {
    const trace_opts: ?Trace.Options = if (self.options.enable_trace) self.options.trace_options else null;
    const unit = try self.env.linkArtifact(artifact, symbols, origin_path, self.env.global_object, trace_opts);
    return self.execEntryUnit(unit, origin_path);
}

/// Links and executes a pre-compiled `Artifact` with an optional caller-owned `Trace`.
pub fn runWithTrace(
    self: *Machine,
    artifact: *const Compiler.Artifact,
    symbols: *const Symbols,
    trace: ?*Trace,
) Error!void {
    return self.runArtifactWithTrace(artifact, symbols, null, trace);
}

/// Links and executes a pre-compiled `Artifact` with both `origin_path` and an external `Trace`.
pub fn runArtifactWithTrace(
    self: *Machine,
    artifact: *const Compiler.Artifact,
    symbols: *const Symbols,
    origin_path: ?[]const u8,
    trace: ?*Trace,
) Error!void {
    const unit = try self.env.linkArtifact(artifact, symbols, origin_path, self.env.global_object, null);
    unit.external_trace = trace;
    defer unit.external_trace = null;
    return self.execEntryUnit(unit, origin_path);
}

fn execEntryUnit(self: *Machine, unit: *Unit, origin_path: ?[]const u8) Error!void {
    if (origin_path) |p| {
        const canonical = try self.env.resolveModulePath(null, p);
        defer self.gpa.free(canonical);

        const registered = try self.env.beginModuleLoad(canonical);
        var finished = false;
        errdefer if (registered and !finished) self.env.abortModuleLoad(canonical);

        const res = try self.runUnit(unit, .{ .heap = unit.global_object }, null);
        if (res == .heap) self.env.gc.deref(null, res.heap);
        if (registered) {
            try self.env.finishModuleLoad(canonical, self.env.global_object);
            finished = true;
        }
        return;
    }
    const res = try self.runUnit(unit, .{ .heap = unit.global_object }, null);
    if (res == .heap) self.env.gc.deref(null, res.heap);
}

/// Returns the active frame's `global_object` (or `env.global_object` if no frame is active).
pub fn currentGlobalObject(self: *const Machine) *GcObject {
    if (self.frames.items.len > 0) {
        return self.env.units.items[self.frames.items[self.frames.items.len - 1].unit_id].global_object;
    }
    return self.env.global_object;
}

/// Compiles and re-entrantly executes dynamic Lox code for `eval`, `instance_eval`,
/// or `class_eval`, returning 1 caller-owned reference if the result is `.heap`.
pub fn evalDynamic(
    self: *Machine,
    source: []const u8,
    receiver: Value,
    target_global: ?*GcObject,
    mode: Compiler.Mode,
    superclass: ?*GcObject,
) Error!Value {
    const caller_unit: ?*Unit = if (self.frames.items.len > 0)
        self.env.units.items[self.frames.items[self.frames.items.len - 1].unit_id]
    else
        null;

    const global_obj = target_global orelse if (caller_unit) |u| u.global_object else self.env.global_object;
    const origin_dir = if (caller_unit) |u| u.source_dir else null;
    const label = switch (mode) {
        .eval => "<eval>",
        .instance_eval => "<instance_eval>",
        .class_eval => "<class_eval>",
        .script => "<script>",
    };
    const trace_opts: ?Trace.Options = if (self.options.enable_trace) self.options.trace_options else null;
    const unit = try self.env.compileEvalSource(
        source,
        label,
        origin_dir,
        global_obj,
        .{ .mode = mode, .has_superclass = superclass != null },
        trace_opts,
    );
    return self.runUnit(unit, receiver, superclass);
}

/// Resolves, caches, compiles, and re-entrantly executes an isolated Lox module
/// for `import(specifier)`, returning 1 caller-owned reference to its `Module` instance.
pub fn importModule(self: *Machine, specifier: []const u8) Error!Value {
    if (specifier.len == 0) {
        try self.env.setDiagnostic("import path must not be empty", .{});
        return error.ImportError;
    }

    const caller_dir: ?[]const u8 = if (self.frames.items.len > 0)
        self.env.units.items[self.frames.items[self.frames.items.len - 1].unit_id].source_dir
    else
        null;

    const exact_key = try self.env.resolveModulePath(caller_dir, specifier);
    defer self.gpa.free(exact_key);

    const ext_key: ?[]u8 = if (std.Io.Dir.path.extension(exact_key).len == 0)
        try std.fmt.allocPrint(self.gpa, "{s}.lox", .{exact_key})
    else
        null;
    defer if (ext_key) |k| self.gpa.free(k);

    // 1. Check module cache (and active loading set for cycle detection) first.
    if (self.env.modules.get(exact_key)) |state| switch (state) {
        .loading => return error.CircularImport,
        .loaded => |mod_val| return self.retain(.{ .heap = mod_val }),
    };
    if (ext_key) |ek| {
        if (self.env.modules.get(ek)) |state| switch (state) {
            .loading => return error.CircularImport,
            .loaded => |mod_val| return self.retain(.{ .heap = mod_val }),
        };
    }

    // 2. Load source via `env.loader`, falling back to `<specifier>.lox` when extensionless.
    var chosen_key: []const u8 = exact_key;
    const source = self.env.loader.load(self.gpa, exact_key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => {
            try self.env.setDiagnostic("cannot read module '{s}'", .{exact_key});
            return error.ImportError;
        },
        error.FileNotFound => blk: {
            if (ext_key) |ek| {
                const fallback_src = self.env.loader.load(self.gpa, ek) catch |err2| switch (err2) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.FileNotFound => {
                        try self.env.setDiagnostic("module not found: '{s}'", .{specifier});
                        return error.ImportError;
                    },
                    error.ReadFailed => {
                        try self.env.setDiagnostic("cannot read module '{s}'", .{ek});
                        return error.ImportError;
                    },
                };
                chosen_key = ek;
                break :blk fallback_src;
            }
            try self.env.setDiagnostic("module not found: '{s}'", .{specifier});
            return error.ImportError;
        },
    };
    defer self.gpa.free(source);

    // Re-check chosen_key in case of normalized alias.
    if (self.env.modules.get(chosen_key)) |state| switch (state) {
        .loading => return error.CircularImport,
        .loaded => |mod_val| return self.retain(.{ .heap = mod_val }),
    };

    // 3. Allocate isolated `Module` instance, compile unit, and execute re-entrantly.
    const mod_inst = try Instance.alloc(self.env.gc, self.env.builtinClass(.module));
    defer self.env.gc.deref(null, mod_inst);

    const trace_opts: ?Trace.Options = if (self.options.enable_trace) self.options.trace_options else null;
    const unit = try self.env.compileModuleSource(source, chosen_key, mod_inst, trace_opts);

    const registered = try self.env.beginModuleLoad(chosen_key);
    var finished = false;
    errdefer if (registered and !finished) self.env.abortModuleLoad(chosen_key);

    const res = try self.runUnit(unit, .{ .heap = mod_inst }, null);
    if (res == .heap) self.env.gc.deref(null, res.heap);
    try self.env.finishModuleLoad(chosen_key, mod_inst);
    finished = true;

    return self.retain(.{ .heap = mod_inst });
}

/// Executes `unit`'s top-level frame re-entrantly atop the current register/frame stack,
/// binding `R0 = receiver` (and `R1 = superclass` when non-null for `class_eval`).
/// Returned `.heap` values transfer 1 caller-owned RC reference.
pub fn runUnit(self: *Machine, unit: *Unit, entry_receiver: Value, superclass: ?*GcObject) Error!Value {
    const saved_frames = self.frames.items.len;
    const saved_regs = self.regs.items.len;
    errdefer self.unwindTo(saved_frames, saved_regs);

    try self.pushFrame(.{
        .code = unit.script_code,
        .unit_id = unit.id,
        .func_id = 0,
        .base = saved_regs,
        .reg_count = unit.script_regs,
        .closure = null,
        .return_dst = null,
    });
    try self.writeReg(saved_regs, entry_receiver);
    if (superclass) |sc| {
        try self.writeReg(saved_regs + 1, .{ .heap = sc });
    }
    if (unit.trace()) |t| t.recordFuncCall(0);

    while (self.frames.items.len > saved_frames) {
        const frame_idx = self.frames.items.len - 1;
        const frame = &self.frames.items[frame_idx];
        const op = frame.code[frame.ip];
        const cur_ip = frame.ip;
        const cur_unit_id = frame.unit_id;
        const func_id = frame.func_id;
        frame.ip += 1;
        const base = frame.base;

        const cur_unit = self.env.units.items[cur_unit_id];
        const cur_trace = cur_unit.trace();

        switch (op) {
            .load_const => |lc| try self.writeReg(base + lc.dst, cur_unit.constants[lc.index]),
            .move => |m| try self.writeReg(base + m.dst, self.regs.items[base + m.src]),
            .jump => |target| {
                self.frames.items[frame_idx].ip = target;
                if (target <= cur_ip) {
                    if (cur_trace) |t| t.recordBackedge(func_id, target);
                    try self.runSafepoint();
                }
            },
            .jump_if_false => |j| {
                if (!self.regs.items[base + j.cond].isTruthy()) {
                    self.frames.items[frame_idx].ip = j.target;
                    if (j.target <= cur_ip) {
                        if (cur_trace) |t| t.recordBackedge(func_id, j.target);
                        try self.runSafepoint();
                    }
                }
            },
            .load_global_object => |dst| {
                try self.writeReg(base + dst, .{ .heap = cur_unit.global_object });
            },
            .get_global => |g| {
                const id = cur_unit.sym_map[g.name].id;
                const inst = cur_unit.global_object.as(Instance);
                if (GcTable.get(inst.fields, id)) |val| {
                    try self.writeReg(base + g.dst, val);
                } else if (cur_unit.global_object != self.env.global_object) {
                    if (GcTable.get(self.env.global_object.as(Instance).fields, id)) |env_val| {
                        try self.writeReg(base + g.dst, env_val);
                    } else {
                        try dispatch.getGlobalSlow(self, cur_unit.global_object, base + g.dst, id);
                    }
                } else {
                    try dispatch.getGlobalSlow(self, cur_unit.global_object, base + g.dst, id);
                }
            },
            .define_global => |g| {
                const inst = cur_unit.global_object.as(Instance);
                try GcTable.put(
                    self.env.gc,
                    cur_unit.global_object,
                    &inst.fields,
                    cur_unit.sym_map[g.name].id,
                    self.regs.items[base + g.src],
                );
            },
            .set_global => |g| {
                const id = cur_unit.sym_map[g.name].id;
                const val = self.regs.items[base + g.src];
                const inst = cur_unit.global_object.as(Instance);
                if (GcTable.get(inst.fields, id) != null) {
                    try GcTable.put(self.env.gc, cur_unit.global_object, &inst.fields, id, val);
                } else {
                    try dispatch.setGlobalSlow(self, cur_unit.global_object, base + g.src, id);
                }
            },
            .get_upvalue => |u| {
                const uv_obj = Closure.upvalues(frame.closure.?)[u.index];
                const uv = uv_obj.as(Upvalue);
                const val = if (uv.is_open) self.regs.items[uv.open_slot] else uv.closed.toValue();
                try self.writeReg(base + u.dst, val);
            },
            .set_upvalue => |u| {
                const uv_obj = Closure.upvalues(frame.closure.?)[u.index];
                const uv = uv_obj.as(Upvalue);
                const val = self.regs.items[base + u.src];
                if (uv.is_open) {
                    try self.writeReg(uv.open_slot, val);
                } else {
                    const old = uv.closed.toValue();
                    if (val == .heap) try self.env.gc.ref(uv_obj, val.heap);
                    if (old == .heap) self.env.gc.deref(uv_obj, old.heap);
                    uv.closed = RawValue.fromValue(val);
                }
            },
            .close_upvalues => |r| try self.closeUpvalues(base + r),
            .make_closure => |mc| {
                const func = cur_unit.functions[mc.function];
                const cl_obj = try Closure.alloc(
                    self.env.gc,
                    func.name,
                    cur_unit_id,
                    mc.function,
                    @intCast(func.upvalues.len),
                );
                errdefer self.env.gc.deref(null, cl_obj);

                for (func.upvalues) |desc| {
                    const uv_obj = if (desc.parent_local)
                        try self.captureUpvalue(base + desc.slot)
                    else
                        Closure.upvalues(self.frames.items[frame_idx].closure.?)[desc.slot];
                    try Closure.pushUpvalue(self.env.gc, cl_obj, uv_obj);
                }

                try self.writeReg(base + mc.dst, .{ .heap = cl_obj });
                self.env.gc.deref(null, cl_obj);
            },
            .make_class => |mc| {
                var super_obj: *GcObject = self.env.builtinClass(.object);
                if (mc.superclass) |sc_reg| {
                    const sc_val = self.regs.items[base + sc_reg];
                    if (sc_val != .heap or sc_val.heap.head.kind != .object or obj.tagOf(sc_val.heap) != .class) {
                        return error.SuperclassMustBeClass;
                    }
                    super_obj = sc_val.heap;
                }
                const cls_obj = try Class.alloc(self.env.gc, cur_unit.sym_map[mc.name].id, super_obj);
                errdefer self.env.gc.deref(null, cls_obj);
                try self.writeReg(base + mc.dst, .{ .heap = cls_obj });
                self.env.gc.deref(null, cls_obj);
            },
            .define_method => |dm| {
                const cls_obj = self.regs.items[base + dm.class].heap;
                const closure_val = self.regs.items[base + dm.closure];
                try GcTable.put(
                    self.env.gc,
                    cls_obj,
                    &cls_obj.as(Class).methods,
                    cur_unit.sym_map[dm.message].bare_id,
                    closure_val,
                );
                self.env.class_epoch +%= 1;
            },
            .send => |s| {
                try self.runSafepoint();
                const receiver = self.regs.items[base + s.base];
                const selector = cur_unit.sym_map[s.message];
                const site = if (cur_trace) |t| t.siteAt(func_id, cur_ip) else null;

                if (site) |st| {
                    if (st.jit_stub) |stub| {
                        if (stub.meta.class_epoch == self.env.class_epoch and
                            try self.tryInvokeJitBlock(stub, frame_idx, cur_unit.raw_consts))
                        {
                            continue;
                        }
                    }
                    if (try dispatch.tryFastSend(
                        self,
                        cur_unit,
                        cur_trace.?,
                        st,
                        base + s.dst,
                        receiver,
                        base + s.base + 1,
                        s.argc,
                        selector,
                    )) continue;
                }

                try dispatch.execSend(
                    self,
                    cur_unit,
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
                const site = if (cur_trace) |t| t.siteAt(func_id, cur_ip) else null;
                try dispatch.execSendSuper(
                    self,
                    cur_unit,
                    site,
                    base + ss.send.dst,
                    self.regs.items[base + ss.send.base],
                    self.regs.items[base + ss.start_class],
                    base + ss.send.base + 1,
                    ss.send.argc,
                    cur_unit.sym_map[ss.send.message],
                );
            },
            .ret => |r| {
                const result = self.regs.items[base + r];
                const return_dst = self.frames.items[frame_idx].return_dst;

                if (return_dst) |dst_abs| {
                    try self.writeReg(dst_abs, result);
                    self.popFrame();
                } else {
                    if (result == .heap) try self.env.gc.ref(null, result.heap);
                    errdefer if (result == .heap) self.env.gc.deref(null, result.heap);
                    try self.closeUpvalues(base);
                    self.popFrame();
                    return result;
                }
            },
        }
    }

    return .nil;
}

// ============================================================================
// Internal VM Execution Helpers (shared with `dispatch.zig`)
// ============================================================================

pub inline fn writeReg(self: *Machine, abs_idx: usize, value: Value) Gc.Error!void {
    if (value == .heap) try self.env.gc.ref(self.env.gc.root, value.heap);
    const old = self.regs.items[abs_idx];
    if (old == .heap) self.env.gc.deref(self.env.gc.root, old.heap);
    self.regs.items[abs_idx] = value;
}

pub inline fn runSafepoint(self: *Machine) Gc.Error!void {
    const guard = try self.env.gc.safepoint();
    guard.deinit();
}

pub fn pushFrame(self: *Machine, frame: Frame) Error!void {
    if (self.frames.items.len >= self.options.max_frames) return error.StackOverflow;
    const new_top = frame.base + frame.reg_count;
    try self.regs.ensureTotalCapacity(self.gpa, new_top);
    while (self.regs.items.len < new_top) {
        self.regs.appendAssumeCapacity(.nil);
    }
    try self.frames.append(self.gpa, frame);
}

/// Executes an injected GC-free JIT block through the single C-ABI boundary.
/// Returns `true` if the block completed cleanly and updated `frame.ip`;
/// returns `false` on deopt/guard miss so the interpreter executes from `ctx.resume_pc`.
pub fn tryInvokeJitBlock(
    self: *Machine,
    block: Trace.JitBlock,
    frame_idx: usize,
    raw_consts: []const RawValue,
) Error!bool {
    const frame = &self.frames.items[frame_idx];
    if (frame.reg_count > 64) return false;

    if (block.meta.approx_alloc_bytes > 0) {
        try self.runSafepoint();
    }

    var raw_regs: [64]RawValue = undefined;
    const base = frame.base;
    const reg_count = frame.reg_count;
    for (0..reg_count) |i| {
        if ((block.meta.live_in_mask & (@as(u64, 1) << @intCast(i))) != 0) {
            raw_regs[i] = RawValue.fromValue(self.regs.items[base + i]);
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

    for (0..reg_count) |i| {
        if ((block.meta.live_out_mask & (@as(u64, 1) << @intCast(i))) != 0) {
            try self.writeReg(base + i, raw_regs[i].toValue());
        }
    }

    self.frames.items[frame_idx].ip = ctx.resume_pc;
    return reason == .ok;
}

fn popFrame(self: *Machine) void {
    const popped = self.frames.pop().?;
    const end = popped.base + popped.reg_count;
    for (self.regs.items[popped.base..end]) |val| {
        if (val == .heap) self.env.gc.deref(self.env.gc.root, val.heap);
    }
    self.regs.shrinkRetainingCapacity(popped.base);
}

fn unwindTo(self: *Machine, min_frames: usize, min_regs: usize) void {
    while (self.open_upvalues) |uv_obj| {
        const uv = uv_obj.as(Upvalue);
        if (uv.open_slot < min_regs) break;
        const next = uv.next_open;
        uv.next_open = null;
        uv.is_open = false;
        self.open_upvalues = next;
        self.env.gc.deref(self.env.gc.root, uv_obj);
    }
    for (self.regs.items[min_regs..]) |val| {
        if (val == .heap) self.env.gc.deref(self.env.gc.root, val.heap);
    }
    self.regs.shrinkRetainingCapacity(min_regs);
    self.frames.shrinkRetainingCapacity(min_frames);
}

fn captureUpvalue(self: *Machine, stack_slot: usize) Gc.Error!*GcObject {
    var prev: ?*GcObject = null;
    var cur = self.open_upvalues;
    while (cur) |uv_obj| {
        const uv = uv_obj.as(Upvalue);
        if (uv.open_slot == stack_slot) return uv_obj;
        if (uv.open_slot < stack_slot) break;
        prev = uv_obj;
        cur = uv.next_open;
    }

    const new_uv = try Upvalue.allocOpen(self.env.gc, stack_slot);
    errdefer self.env.gc.deref(null, new_uv);
    try self.env.gc.ref(self.env.gc.root, new_uv);
    self.env.gc.deref(null, new_uv);

    new_uv.as(Upvalue).next_open = cur;
    if (prev) |p| {
        p.as(Upvalue).next_open = new_uv;
    } else {
        self.open_upvalues = new_uv;
    }
    return new_uv;
}

fn closeUpvalues(self: *Machine, min_stack_slot: usize) Gc.Error!void {
    while (self.open_upvalues) |uv_obj| {
        const uv = uv_obj.as(Upvalue);
        if (uv.open_slot < min_stack_slot) break;

        const captured = self.regs.items[uv.open_slot];
        if (captured == .heap) try self.env.gc.ref(uv_obj, captured.heap);
        uv.closed = RawValue.fromValue(captured);
        uv.is_open = false;

        const next = uv.next_open;
        uv.next_open = null;
        self.open_upvalues = next;
        self.env.gc.deref(self.env.gc.root, uv_obj);
    }
}
