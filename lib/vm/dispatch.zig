//! Unified Smalltalk-style message dispatch, PIC fast paths, `super` sends,
//! global slow paths, and `method_missing` fallback for `Machine`.

const std = @import("std");
const Symbols = @import("../Symbols.zig");
const value_mod = @import("../value.zig");
const Environment = @import("Environment.zig");
const Machine = @import("Machine.zig");
const Trace = @import("Trace.zig");
const Unit = @import("Unit.zig");
const obj = @import("object.zig");

const Symbol = Symbols.Symbol;
const GcObject = value_mod.GcObject;
const Value = value_mod.Value;
const Closure = obj.Closure;
const Class = obj.Class;
const Instance = obj.Instance;
const BoundMethod = obj.BoundMethod;
const NativeMethod = obj.NativeMethod;
const GcTable = obj.GcTable;
const ResolvedSymbol = Symbols.ResolvedSymbol;
const Error = Machine.Error;
const NativeFn = Environment.NativeFn;

pub inline fn classOf(env: *const Environment, val: Value) *GcObject {
    return switch (val) {
        .nil => env.builtinClass(.nil),
        .boolean => env.builtinClass(.boolean),
        .integer => env.builtinClass(.integer),
        .number => env.builtinClass(.number),
        .symbol => env.builtinClass(.symbol),
        .heap => |o| switch (o.head.kind) {
            .string => env.builtinClass(.string),
            .object => switch (obj.tagOf(o)) {
                .instance => o.as(Instance).class,
                .class => env.builtinClass(.class),
                .closure => env.builtinClass(.closure),
                .bound_method => env.builtinClass(.bound_method),
                .native_method => env.builtinClass(.native_method),
                .upvalue, .table => unreachable,
            },
            .root => unreachable,
        },
    };
}

pub fn getGlobalSlow(
    vm: *Machine,
    global_obj: *GcObject,
    dst_abs: usize,
    id: Symbol,
) Error!void {
    try vm.runSafepoint();
    const env = vm.env;
    const inst = global_obj.as(Instance);
    const recv: Value = .{ .heap = global_obj };

    if (env.symbols.lookupPrefixed(.getter, id)) |getter_id| {
        if (Class.lookupMethod(inst.class, getter_id)) |getter_method| {
            return invokeMethod(vm, dst_abs, recv, getter_method, 0, 0);
        }
    }
    if (Class.lookupMethod(inst.class, id)) |method_obj| {
        const bound = try BoundMethod.alloc(env.gc, recv, method_obj);
        errdefer env.gc.deref(null, bound);
        try vm.writeReg(dst_abs, .{ .heap = bound });
        env.gc.deref(null, bound);
        return;
    }
    if (!try tryMethodMissing(vm, dst_abs, recv, inst.class, .getter, id, 0, 0)) {
        return error.UndefinedVariable;
    }
}

pub fn setGlobalSlow(
    vm: *Machine,
    global_obj: *GcObject,
    src_abs: usize,
    id: Symbol,
) Error!void {
    try vm.runSafepoint();
    const env = vm.env;
    const inst = global_obj.as(Instance);
    const recv: Value = .{ .heap = global_obj };

    if (env.symbols.lookupPrefixed(.setter, id)) |setter_id| {
        if (Class.lookupMethod(inst.class, setter_id)) |setter_method| {
            return invokeMethod(vm, src_abs, recv, setter_method, src_abs, 1);
        }
    }
    if (!try tryMethodMissing(vm, src_abs, recv, inst.class, .setter, id, src_abs, 1)) {
        return error.UndefinedVariable;
    }
}

pub fn tryFastSend(
    vm: *Machine,
    caller_unit: *Unit,
    trace: *Trace,
    site: *Trace.CallSite,
    dst_abs: usize,
    receiver: Value,
    args_start: usize,
    argc: usize,
    selector: ResolvedSymbol,
) Error!bool {
    if (site.len == 0) return false;
    const env = vm.env;

    // 1. Direct callable dispatch (`f(...)`, `Class(...)`, `bound(...)`).
    if (selector.kind == .plain and selector.bare_id == Symbols.wellKnown(.call)) {
        if (receiver != .heap or receiver.heap.head.kind != .object) return false;
        const recv_obj = receiver.heap;
        switch (obj.tagOf(recv_obj)) {
            .closure => {
                const cl = recv_obj.as(Closure);
                const key = Unit.closureKey(cl.unit_id, cl.func_index);
                if (trace.lookup(site, env.builtinClass(.closure), env.class_epoch, .any, key)) |_| {
                    try pushClosureCall(vm, dst_abs, receiver, recv_obj, args_start, argc);
                    return true;
                }
            },
            .class => {
                if (trace.lookup(site, recv_obj, env.class_epoch, .any, null)) |entry| {
                    if (entry.target == .constructor) {
                        const inst_obj = try Instance.alloc(env.gc, recv_obj);
                        errdefer env.gc.deref(null, inst_obj);
                        if (entry.target.constructor.init_method) |init_m| {
                            try invokeMethod(vm, dst_abs, .{ .heap = inst_obj }, init_m, args_start, argc);
                            env.gc.deref(null, inst_obj);
                            return true;
                        }
                        if (argc != 0) return error.ArityMismatch;
                        try vm.writeReg(dst_abs, .{ .heap = inst_obj });
                        env.gc.deref(null, inst_obj);
                        return true;
                    }
                }
            },
            .bound_method => {
                const bm = recv_obj.as(BoundMethod);
                if (trace.lookup(site, bm.method, env.class_epoch, .any, null)) |entry| {
                    if (entry.target == .bound_target) {
                        try invokeMethod(vm, dst_abs, bm.receiver.toValue(), entry.target.bound_target, args_start, argc);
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
            const inst = receiver.heap.as(Instance);
            if (trace.lookup(site, inst.class, env.class_epoch, .any, null)) |entry| {
                switch (entry.target) {
                    .instance_field => {
                        if (GcTable.get(inst.fields, selector.bare_id)) |field_val| {
                            try vm.writeReg(dst_abs, field_val);
                            return true;
                        }
                    },
                    .method_getter => |m_obj| {
                        if (inst.fields == null or GcTable.get(inst.fields, selector.bare_id) == null) {
                            const bound = try BoundMethod.alloc(env.gc, receiver, m_obj);
                            errdefer env.gc.deref(null, bound);
                            try vm.writeReg(dst_abs, .{ .heap = bound });
                            env.gc.deref(null, bound);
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
            const inst_obj = receiver.heap;
            const inst = inst_obj.as(Instance);
            if (trace.lookup(site, inst.class, env.class_epoch, .any, null)) |entry| {
                if (entry.target == .instance_field) {
                    const val = vm.regs.items[args_start];
                    try GcTable.put(env.gc, inst_obj, &inst.fields, selector.bare_id, val);
                    try vm.writeReg(dst_abs, val);
                    return true;
                }
            }
        }
        return false;
    }

    // 3. Plain operators and method sends.
    const guard_class = classOf(env, receiver);
    const arg0_kind: Trace.ArgKind = if (selector.bare_id < Symbols.operator_count and argc == 1)
        Trace.ArgKind.fromValue(vm.regs.items[args_start])
    else
        .any;

    if (trace.lookup(site, guard_class, env.class_epoch, arg0_kind, null)) |entry| {
        if (entry.is_instance_method) {
            const inst_obj = receiver.heap;
            const inst = inst_obj.as(Instance);
            if (inst.fields != null and GcTable.get(inst.fields, selector.bare_id) != null) {
                return false; // Instance field shadows class method.
            }
            if (inst_obj == caller_unit.global_object and inst_obj != env.global_object) {
                const env_fields = env.global_object.as(Instance).fields;
                if (env_fields != null and GcTable.get(env_fields, selector.bare_id) != null) {
                    return false; // Environment global shadows Object method.
                }
            }
        }
        switch (entry.target) {
            .native_method => |fn_ptr| {
                try invokeNativeFn(vm, dst_abs, receiver, fn_ptr, args_start, argc);
                return true;
            },
            .closure => |cl_obj| {
                try pushClosureCall(vm, dst_abs, receiver, cl_obj, args_start, argc);
                return true;
            },
            .instance_field => {
                const inst = receiver.heap.as(Instance);
                if (GcTable.get(inst.fields, selector.bare_id)) |field_val| {
                    try execCall(vm, trace, null, dst_abs, field_val, args_start, argc);
                    return true;
                }
            },
            .env_global_field => {
                const inst_obj = receiver.heap;
                const inst = inst_obj.as(Instance);
                if (inst_obj == caller_unit.global_object and
                    (inst.fields == null or GcTable.get(inst.fields, selector.bare_id) == null))
                {
                    if (GcTable.get(env.global_object.as(Instance).fields, selector.bare_id)) |field_val| {
                        try execCall(vm, trace, null, dst_abs, field_val, args_start, argc);
                        return true;
                    }
                }
            },
            else => {},
        }
    }
    return false;
}

pub fn execSend(
    vm: *Machine,
    caller_unit: *Unit,
    site: ?*Trace.CallSite,
    dst_abs: usize,
    receiver: Value,
    args_start: usize,
    argc: usize,
    selector: ResolvedSymbol,
) Error!void {
    const env = vm.env;
    const caller_trace = caller_unit.trace();
    const is_instance = receiver == .heap and receiver.heap.head.kind == .object and obj.tagOf(receiver.heap) == .instance;

    // Instance property getter / setter / field-shadows-method rules.
    if (is_instance) {
        const inst_obj = receiver.heap;
        const inst = inst_obj.as(Instance);

        switch (selector.kind) {
            .getter => {
                if (GcTable.get(inst.fields, selector.bare_id)) |field_val| {
                    const inst_class = inst.class;
                    if (site) |st| {
                        try caller_trace.?.record(st, .{
                            .guard_class = inst_class,
                            .class_epoch = env.class_epoch,
                            .target = .instance_field,
                        });
                    }
                    try vm.writeReg(dst_abs, field_val);
                    return;
                }
                if (Class.lookupMethod(inst.class, selector.id)) |getter_method| {
                    return invokeMethod(vm, dst_abs, receiver, getter_method, args_start, argc);
                }
                if (Class.lookupMethod(inst.class, selector.bare_id)) |method_obj| {
                    const inst_class = inst.class;
                    const dispatch_epoch = env.class_epoch;
                    const bound = try BoundMethod.alloc(env.gc, receiver, method_obj);
                    errdefer env.gc.deref(null, bound);
                    if (site) |st| {
                        try caller_trace.?.record(st, .{
                            .guard_class = inst_class,
                            .class_epoch = dispatch_epoch,
                            .is_instance_method = true,
                            .target = .{ .method_getter = method_obj },
                        });
                    }
                    try vm.writeReg(dst_abs, .{ .heap = bound });
                    env.gc.deref(null, bound);
                    return;
                }
                if (try tryMethodMissing(vm, dst_abs, receiver, inst.class, .none, selector.id, args_start, argc)) {
                    return;
                }
                return if (inst_obj == caller_unit.global_object) error.UndefinedVariable else error.UndefinedProperty;
            },
            .setter => {
                std.debug.assert(argc == 1);
                if (Class.lookupMethod(inst.class, selector.id)) |setter_method| {
                    return invokeMethod(vm, dst_abs, receiver, setter_method, args_start, argc);
                }
                const inst_class = inst.class;
                const val = vm.regs.items[args_start];
                try GcTable.put(env.gc, inst_obj, &inst.fields, selector.bare_id, val);
                if (site) |st| {
                    try caller_trace.?.record(st, .{
                        .guard_class = inst_class,
                        .class_epoch = env.class_epoch,
                        .target = .instance_field,
                    });
                }
                try vm.writeReg(dst_abs, val);
                return;
            },
            .plain => {
                // Fields shadow methods of the same name.
                if (GcTable.get(inst.fields, selector.bare_id)) |field_val| {
                    if (site) |st| {
                        try caller_trace.?.record(st, .{
                            .guard_class = inst.class,
                            .class_epoch = env.class_epoch,
                            .target = .instance_field,
                        });
                    }
                    return execCall(vm, caller_trace, null, dst_abs, field_val, args_start, argc);
                }
                // Unqualified global call inside an imported module falls back to `env.global_object`.
                if (inst_obj == caller_unit.global_object and inst_obj != env.global_object) {
                    if (GcTable.get(env.global_object.as(Instance).fields, selector.bare_id)) |env_field_val| {
                        if (site) |st| {
                            try caller_trace.?.record(st, .{
                                .guard_class = inst.class,
                                .class_epoch = env.class_epoch,
                                .target = .env_global_field,
                            });
                        }
                        return execCall(vm, caller_trace, null, dst_abs, env_field_val, args_start, argc);
                    }
                }
            },
        }
    } else switch (selector.kind) {
        .setter => {
            const cls = classOf(env, receiver);
            if (Class.lookupMethod(cls, selector.id)) |setter_method| {
                return invokeMethod(vm, dst_abs, receiver, setter_method, args_start, argc);
            }
            if (try tryMethodMissing(vm, dst_abs, receiver, cls, .none, selector.id, args_start, argc)) {
                return;
            }
            return error.UndefinedProperty;
        },
        .getter => {
            const cls = classOf(env, receiver);
            if (Class.lookupMethod(cls, selector.id)) |getter_method| {
                return invokeMethod(vm, dst_abs, receiver, getter_method, args_start, argc);
            }
            if (Class.lookupMethod(cls, selector.bare_id)) |method_obj| {
                const bound = try BoundMethod.alloc(env.gc, receiver, method_obj);
                errdefer env.gc.deref(null, bound);
                try vm.writeReg(dst_abs, .{ .heap = bound });
                env.gc.deref(null, bound);
                return;
            }
            if (try tryMethodMissing(vm, dst_abs, receiver, cls, .none, selector.id, args_start, argc)) {
                return;
            }
            return error.UndefinedProperty;
        },
        .plain => {},
    }

    // Callable dispatch ("call").
    if (selector.bare_id == Symbols.wellKnown(.call)) {
        return execCall(vm, caller_trace, site, dst_abs, receiver, args_start, argc);
    }

    // Standard Smalltalk class-hierarchy method lookup.
    const cls = classOf(env, receiver);
    if (Class.lookupMethod(cls, selector.bare_id)) |method_obj| {
        const arg0_kind: Trace.ArgKind = if (selector.bare_id < Symbols.operator_count and argc == 1)
            Trace.ArgKind.fromValue(vm.regs.items[args_start])
        else
            .any;
        const dispatch_epoch = env.class_epoch;
        const tag = obj.tagOf(method_obj);
        const native_fn: ?*const anyopaque = if (tag == .native_method) method_obj.as(NativeMethod).func else null;
        if (site) |st| {
            const target_opt: ?Trace.Target = switch (tag) {
                .closure => .{ .closure = method_obj },
                .native_method => .{ .native_method = native_fn.? },
                else => null,
            };
            if (target_opt) |target| {
                try caller_trace.?.record(st, .{
                    .guard_class = cls,
                    .class_epoch = dispatch_epoch,
                    .arg0_kind = arg0_kind,
                    .is_instance_method = is_instance,
                    .target = target,
                });
            }
        }
        return switch (tag) {
            .closure => pushClosureCall(vm, dst_abs, receiver, method_obj, args_start, argc),
            .native_method => invokeNativeFn(vm, dst_abs, receiver, native_fn.?, args_start, argc),
            else => error.NotCallable,
        };
    }

    if (selector.bare_id != Symbols.wellKnown(.method_missing)) {
        if (try tryMethodMissing(vm, dst_abs, receiver, cls, .none, selector.id, args_start, argc)) {
            return;
        }
    }

    if (selector.bare_id < Symbols.operator_count) return error.InvalidOperand;
    if (is_instance and receiver.heap == caller_unit.global_object) return error.UndefinedVariable;
    return error.UndefinedProperty;
}

pub fn execSendSuper(
    vm: *Machine,
    caller_unit: *Unit,
    site: ?*Trace.CallSite,
    dst_abs: usize,
    receiver: Value,
    super_val: Value,
    args_start: usize,
    argc: usize,
    selector: ResolvedSymbol,
) Error!void {
    if (super_val != .heap or super_val.heap.head.kind != .object or obj.tagOf(super_val.heap) != .class) {
        return error.SuperclassMustBeClass;
    }
    const env = vm.env;
    const caller_trace = caller_unit.trace();
    const super_class = super_val.heap;

    if (site) |st| {
        if (caller_trace.?.lookup(st, super_class, env.class_epoch, .any, null)) |entry| {
            switch (entry.target) {
                .closure => |cl_obj| {
                    return pushClosureCall(vm, dst_abs, receiver, cl_obj, args_start, argc);
                },
                .native_method => |fn_ptr| {
                    return invokeNativeFn(vm, dst_abs, receiver, fn_ptr, args_start, argc);
                },
                .method_getter => |m_obj| {
                    const bound = try BoundMethod.alloc(env.gc, receiver, m_obj);
                    errdefer env.gc.deref(null, bound);
                    try vm.writeReg(dst_abs, .{ .heap = bound });
                    env.gc.deref(null, bound);
                    return;
                },
                else => {},
            }
        }
    }

    if (selector.kind == .getter) {
        if (Class.lookupMethod(super_class, selector.id)) |getter_method| {
            return invokeMethod(vm, dst_abs, receiver, getter_method, args_start, argc);
        }
    }

    const method_obj = Class.lookupMethod(super_class, selector.bare_id) orelse {
        if (selector.bare_id != Symbols.wellKnown(.method_missing) and
            try tryMethodMissing(vm, dst_abs, receiver, super_class, .none, selector.id, args_start, argc))
        {
            return;
        }
        return error.UndefinedProperty;
    };

    if (selector.kind == .getter) {
        const dispatch_epoch = env.class_epoch;
        const bound = try BoundMethod.alloc(env.gc, receiver, method_obj);
        errdefer env.gc.deref(null, bound);
        if (site) |st| {
            try caller_trace.?.record(st, .{
                .guard_class = super_class,
                .class_epoch = dispatch_epoch,
                .target = .{ .method_getter = method_obj },
            });
        }
        try vm.writeReg(dst_abs, .{ .heap = bound });
        env.gc.deref(null, bound);
    } else {
        const dispatch_epoch = env.class_epoch;
        const tag = obj.tagOf(method_obj);
        const native_fn: ?*const anyopaque = if (tag == .native_method) method_obj.as(NativeMethod).func else null;
        if (site) |st| {
            const target_opt: ?Trace.Target = switch (tag) {
                .closure => .{ .closure = method_obj },
                .native_method => .{ .native_method = native_fn.? },
                else => null,
            };
            if (target_opt) |target| {
                try caller_trace.?.record(st, .{
                    .guard_class = super_class,
                    .class_epoch = dispatch_epoch,
                    .target = target,
                });
            }
        }
        return switch (tag) {
            .closure => pushClosureCall(vm, dst_abs, receiver, method_obj, args_start, argc),
            .native_method => invokeNativeFn(vm, dst_abs, receiver, native_fn.?, args_start, argc),
            else => error.NotCallable,
        };
    }
}

pub fn execCall(
    vm: *Machine,
    caller_trace: ?*Trace,
    site: ?*Trace.CallSite,
    dst_abs: usize,
    callee: Value,
    args_start: usize,
    argc: usize,
) Error!void {
    const env = vm.env;
    const sym_call = Symbols.wellKnown(.call);
    if (callee != .heap or callee.heap.head.kind != .object) {
        if (try tryMethodMissing(vm, dst_abs, callee, classOf(env, callee), .none, sym_call, args_start, argc)) {
            return;
        }
        return error.NotCallable;
    }
    const callee_obj = callee.heap;
    switch (obj.tagOf(callee_obj)) {
        .closure => {
            const cl = callee_obj.as(Closure);
            const key = Unit.closureKey(cl.unit_id, cl.func_index);
            if (site) |st| {
                try caller_trace.?.record(st, .{
                    .guard_class = env.builtinClass(.closure),
                    .class_epoch = env.class_epoch,
                    .target = .{ .closure_func = key },
                });
            }
            try pushClosureCall(vm, dst_abs, callee, callee_obj, args_start, argc);
        },
        .bound_method => {
            const bm = callee_obj.as(BoundMethod);
            const recv = bm.receiver.toValue();
            const method = bm.method;
            if (site) |st| {
                try caller_trace.?.record(st, .{
                    .guard_class = method,
                    .class_epoch = env.class_epoch,
                    .target = .{ .bound_target = method },
                });
            }
            try invokeMethod(vm, dst_abs, recv, method, args_start, argc);
        },
        .native_method => {
            try invokeNative(vm, dst_abs, .nil, callee_obj, args_start, argc);
        },
        .class => {
            const init_method = Class.lookupMethod(callee_obj, Symbols.wellKnown(.init));
            const dispatch_epoch = env.class_epoch;
            if (init_method == null and argc != 0) return error.ArityMismatch;

            const inst_obj = try Instance.alloc(env.gc, callee_obj);
            errdefer env.gc.deref(null, inst_obj);

            if (site) |st| {
                try caller_trace.?.record(st, .{
                    .guard_class = callee_obj,
                    .class_epoch = dispatch_epoch,
                    .target = .{ .constructor = .{ .init_method = init_method } },
                });
            }
            if (init_method) |im| {
                try invokeMethod(vm, dst_abs, .{ .heap = inst_obj }, im, args_start, argc);
                env.gc.deref(null, inst_obj);
            } else {
                try vm.writeReg(dst_abs, .{ .heap = inst_obj });
                env.gc.deref(null, inst_obj);
            }
        },
        .instance => {
            const cls = callee_obj.as(Instance).class;
            if (Class.lookupMethod(cls, sym_call)) |call_method| {
                return invokeMethod(vm, dst_abs, callee, call_method, args_start, argc);
            }
            if (try tryMethodMissing(vm, dst_abs, callee, cls, .none, sym_call, args_start, argc)) {
                return;
            }
            return error.NotCallable;
        },
        .upvalue, .table => unreachable,
    }
}

fn tryMethodMissing(
    vm: *Machine,
    dst_abs: usize,
    receiver: Value,
    start_class: *GcObject,
    prefix: Symbols.Prefix,
    selector_id: Symbol,
    args_start: usize,
    argc: usize,
) Error!bool {
    const mm_method = Class.lookupMethod(start_class, Symbols.wellKnown(.method_missing)) orelse return false;
    try invokeMethodMissing(vm, dst_abs, receiver, mm_method, prefix, selector_id, args_start, argc);
    return true;
}

fn invokeMethodMissing(
    vm: *Machine,
    dst_abs: usize,
    receiver: Value,
    mm_method: *GcObject,
    prefix: Symbols.Prefix,
    selector_id: Symbol,
    args_start: usize,
    argc: usize,
) Error!void {
    const env = vm.env;
    const sel_id = try env.symbols.internPrefixed(env.gpa, prefix, selector_id);
    const sel_val: Value = .{ .symbol = sel_id };

    switch (obj.tagOf(mm_method)) {
        .closure => {
            const cl = mm_method.as(Closure);
            const target_unit = env.units.items[cl.unit_id];
            const func = target_unit.functions[cl.func_index];
            if (1 + argc != func.arity) return error.ArityMismatch;

            const func_id: u32 = cl.func_index + 1;
            const target_trace = target_unit.trace();

            const new_base = vm.regs.items.len;
            try vm.pushFrame(.{
                .code = func.code,
                .unit_id = cl.unit_id,
                .func_id = func_id,
                .base = new_base,
                .reg_count = func.reg_count,
                .closure = mm_method,
                .return_dst = dst_abs,
            });
            if (target_trace) |t| t.recordFuncCall(func_id);

            try vm.writeReg(new_base, receiver);
            try vm.writeReg(new_base + 1, sel_val);
            for (0..argc) |i| {
                const arg = vm.regs.items[args_start + i];
                try vm.writeReg(new_base + 2 + i, arg);
            }

            if (target_trace) |t| {
                if (t.functionProfile(func_id).jit_block) |block| {
                    if (block.meta.class_epoch == env.class_epoch) {
                        _ = try vm.tryInvokeJitBlock(block, vm.frames.items.len - 1, target_unit.raw_consts, null);
                    }
                }
            }
        },
        .native_method => {
            const total = 1 + argc;
            var stack_buf: [16]Value = undefined;
            const mm_args = if (total <= stack_buf.len)
                stack_buf[0..total]
            else
                try vm.gpa.alloc(Value, total);
            defer if (total > stack_buf.len) vm.gpa.free(mm_args);

            mm_args[0] = sel_val;
            if (argc > 0) {
                @memcpy(mm_args[1..], vm.regs.items[args_start .. args_start + argc]);
            }

            const func: NativeFn = @ptrCast(@alignCast(mm_method.as(NativeMethod).func));
            const result = try func(vm, receiver, mm_args);
            errdefer if (result == .heap) env.gc.deref(null, result.heap);
            try vm.writeReg(dst_abs, result);
            if (result == .heap) env.gc.deref(null, result.heap);
        },
        else => return error.NotCallable,
    }
}

fn invokeMethod(
    vm: *Machine,
    dst_abs: usize,
    receiver: Value,
    method_obj: *GcObject,
    args_start: usize,
    argc: usize,
) Error!void {
    switch (obj.tagOf(method_obj)) {
        .closure => return pushClosureCall(vm, dst_abs, receiver, method_obj, args_start, argc),
        .native_method => return invokeNative(vm, dst_abs, receiver, method_obj, args_start, argc),
        else => return error.NotCallable,
    }
}

fn pushClosureCall(
    vm: *Machine,
    dst_abs: usize,
    receiver: Value,
    closure_obj: *GcObject,
    args_start: usize,
    argc: usize,
) Error!void {
    const env = vm.env;
    const cl = closure_obj.as(Closure);
    const target_unit = env.units.items[cl.unit_id];
    const func = target_unit.functions[cl.func_index];
    if (argc != func.arity) return error.ArityMismatch;

    const func_id: u32 = cl.func_index + 1;
    const target_trace = target_unit.trace();

    const new_base = vm.regs.items.len;
    try vm.pushFrame(.{
        .code = func.code,
        .unit_id = cl.unit_id,
        .func_id = func_id,
        .base = new_base,
        .reg_count = func.reg_count,
        .closure = closure_obj,
        .return_dst = dst_abs,
    });
    if (target_trace) |t| t.recordFuncCall(func_id);

    try vm.writeReg(new_base, receiver);
    for (0..argc) |i| {
        const arg = vm.regs.items[args_start + i];
        try vm.writeReg(new_base + 1 + i, arg);
    }

    // Function-level GC-free JIT injection hook.
    if (target_trace) |t| {
        if (t.functionProfile(func_id).jit_block) |block| {
            if (block.meta.class_epoch == env.class_epoch) {
                _ = try vm.tryInvokeJitBlock(block, vm.frames.items.len - 1, target_unit.raw_consts, null);
            }
        }
    }
}

inline fn invokeNative(
    vm: *Machine,
    dst_abs: usize,
    receiver: Value,
    native_obj: *GcObject,
    args_start: usize,
    argc: usize,
) Error!void {
    return invokeNativeFn(vm, dst_abs, receiver, native_obj.as(NativeMethod).func, args_start, argc);
}

inline fn invokeNativeFn(
    vm: *Machine,
    dst_abs: usize,
    receiver: Value,
    func_ptr: *const anyopaque,
    args_start: usize,
    argc: usize,
) Error!void {
    const func: NativeFn = @ptrCast(@alignCast(func_ptr));
    const args = vm.regs.items[args_start .. args_start + argc];
    const result = try func(vm, receiver, args);
    errdefer if (result == .heap) vm.env.gc.deref(null, result.heap);
    try vm.writeReg(dst_abs, result);
    if (result == .heap) vm.env.gc.deref(null, result.heap);
}
