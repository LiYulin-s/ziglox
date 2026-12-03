//! Side-channel message trace, 4-entry polymorphic overload chains (PIC),
//! hotspot counters, and GC-free JIT injection points for `ziglox`.
//!
//! Keeps `Compiler.Artifact.code` completely immutable by indexing a pre-allocated
//! side table by `(func_id, pc)`. Every `send` / `send_super` site maintains up to
//! `max_chain_len` overload entries before degrading to `megamorphic` (which
//! immediately releases all cached GC references so memory stays bounded and
//! leak-free under both `Refcount` and `Tracing`).
//!
//! JIT blocks injected via `JitBlock` are forbidden from invoking GC directly:
//! they declare `approx_alloc_bytes` in `JitBlockMeta` and cross the VM boundary
//! through a single C-ABI signature `fn (*JitExecCtx) callconv(.c) u32`.

const std = @import("std");
const bytecode = @import("../bytecode.zig");
const Symbols = @import("../Symbols.zig");
const value_mod = @import("../value.zig");
const obj = @import("object.zig");

const Symbol = bytecode.Symbol;
const Bytecode = bytecode.Bytecode;
const Compiler = bytecode.Compiler;
const Gc = value_mod.Gc;
const GcObject = value_mod.GcObject;
const Value = value_mod.Value;
const RawValue = value_mod.RawValue;
const Trace = @This();

pub const max_chain_len: usize = 4;
pub const no_site: u32 = std.math.maxInt(u32);

pub const SiteKind = enum(u8) {
    send,
    send_super,
};

pub const SiteState = enum(u8) {
    uninitialized,
    monomorphic,
    polymorphic,
    megamorphic,
};

/// Lightweight argument type guard for 1-arg built-in operators (e.g. `+`).
pub const ArgKind = enum(u8) {
    any,
    nil,
    boolean,
    integer,
    number,
    symbol,
    string,
    object,

    pub fn fromValue(val: Value) ArgKind {
        return switch (val) {
            .nil => .nil,
            .boolean => .boolean,
            .integer => .integer,
            .number => .number,
            .symbol => .symbol,
            .heap => |o| switch (o.head.kind) {
                .string => .string,
                .object => .object,
                .root => unreachable,
            },
        };
    }
};

/// Resolved dispatch target cached inside an overload chain entry.
pub const Target = union(enum) {
    /// Direct type-erased pointer to `Machine.NativeFn` (zero `*GcObject` retention).
    native_method: *const anyopaque,
    /// Direct class method closure (`*GcObject`, retained while in chain).
    closure: *GcObject,
    /// `send "call"` targeting a closure with packed `(unit_id << 32) | func_index` (no `*GcObject` retention).
    closure_func: u64,
    /// Bound method underlying target (`*GcObject` closure or native method, retained while in chain).
    bound_target: *GcObject,
    /// Class constructor call with cached optional `init` method (`*GcObject`, retained while in chain).
    constructor: struct { init_method: ?*GcObject },
    /// Instance field read/write hit (profiles class for future Shapes / Hidden Classes).
    instance_field,
    /// Module global call resolved via fallback to `Environment.global_object` fields.
    env_global_field,
    /// Getter that resolved to a class method (`*GcObject`, retained while in chain).
    method_getter: *GcObject,
};

pub const OverloadEntry = struct {
    /// Guard key: receiver's `Class` (or `start_class` for `send_super`, or target method for bound calls).
    guard_class: *GcObject,
    /// Snapshot of `Machine.class_epoch` when recorded (invalidated on `define_method`).
    class_epoch: u32,
    /// Optional arg0 guard for 1-arg built-in operators (`.any` when unused).
    arg0_kind: ArgKind = .any,
    /// True when receiver is an `.instance` and plain method dispatch must check field shadowing.
    is_instance_method: bool = false,
    /// Resolved executable target.
    target: Target,
    /// Per-branch hit count (used for JIT branch weighting and move-to-front ordering).
    hits: u64 = 0,
};

/// Exit status returned from a GC-free JIT block back to the VM interpreter:
/// - `ok`: region completed; commit `live_out_mask` (RC-safe) and resume at `ctx.resume_pc`.
/// - `deopt_guard`: speculative guard failed with no committed outputs; do NOT commit
///   `live_out_mask`. Send-site stubs fall back to interpreting the current send once;
///   function entries resume at `ctx.resume_pc`.
/// - `need_alloc`: partial progress requires GC allocation; commit `live_out_mask`,
///   run a GC safepoint, then resume at `ctx.resume_pc` (or fall back to the current
///   send if `ctx.resume_pc == current_op_pc`).
/// - `need_slowpath`: partial progress requires interpreter slowpath; commit `live_out_mask`,
///   then resume at `ctx.resume_pc` (or fall back to the current send if
///   `ctx.resume_pc == current_op_pc`).
/// - `runtime_error`: block detected a runtime error; do NOT commit `live_out_mask` or
///   update `frame.ip`, and propagate `ctx.runtime_error` (or `JitRuntimeError`) as a VM error.
pub const ExitReason = enum(u32) {
    ok = 0,
    deopt_guard = 1,
    need_alloc = 2,
    need_slowpath = 3,
    runtime_error = 4,

    pub fn fromCode(code: u32) ?ExitReason {
        return switch (code) {
            0 => .ok,
            1 => .deopt_guard,
            2 => .need_alloc,
            3 => .need_slowpath,
            4 => .runtime_error,
            else => null,
        };
    }
};

/// Optional C-ABI runtime error code carried on `JitExecCtx` when exiting with `.runtime_error`.
pub const RuntimeError = enum(u32) {
    none = 0,
    invalid_operand = 1,
    division_by_zero = 2,
    not_callable = 3,
    arity_mismatch = 4,
    undefined_variable = 5,
    undefined_property = 6,
    superclass_must_be_class = 7,
    stack_overflow = 8,
    _,
};

/// Single C-ABI execution context shared across `VM -> JIT -> VM`.
/// Every referenced value type (`RawValue`, `GcObject`, `Class`, `Instance`, ...) is `extern struct`.
pub const JitExecCtx = extern struct {
    regs: [*]RawValue,
    consts: [*]const RawValue,
    bump_cur: ?[*]u8 = null,
    bump_end: ?[*]u8 = null,
    resume_pc: u32 = 0,
    exit_reason: ExitReason = .ok,
    runtime_error: RuntimeError = .none,
};

/// The sole C-ABI entry signature for injected JIT blocks.
pub const JitBlockFn = *const fn (ctx: *JitExecCtx) callconv(.c) u32;

/// Metadata describing a GC-free JIT block and its entry pre-check requirements.
pub const JitBlockMeta = struct {
    func_id: u32,
    start_pc: u32,
    end_pc: u32,
    /// Approximate bytes allocated by this block (0 = allocation-free; no GC pre-check).
    approx_alloc_bytes: u32 = 0,
    /// Required `Machine.class_epoch`; mismatch falls back to interpreter.
    class_epoch: u32 = 0,
    /// Bitmasks of registers read at entry / written at exit (eliminates mid-block stack maps).
    live_in_mask: u64 = 0,
    live_out_mask: u64 = 0,
};

pub const JitBlock = struct {
    entry: JitBlockFn,
    meta: JitBlockMeta,
};

pub const CallSite = struct {
    func_id: u32,
    pc: u32,
    kind: SiteKind,
    argc: u16,
    state: SiteState = .uninitialized,
    len: u8 = 0,
    hot_notified: bool = false,
    total_hits: u64 = 0,
    fast_hits: u64 = 0,
    miss_count: u32 = 0,
    chain: [max_chain_len]OverloadEntry = undefined,
    /// Site-level JIT stub injection point.
    jit_stub: ?JitBlock = null,
};

pub const FunctionProfile = struct {
    func_id: u32,
    name: Symbol,
    calls: u64 = 0,
    backedges: u64 = 0,
    hot_notified: bool = false,
    loop_hot_notified: bool = false,
    site_offset: u32,
    code_len: u32,
    /// Function-level JIT entry injection point.
    jit_block: ?JitBlock = null,
};

pub const Event = union(enum) {
    site_transition: struct {
        site: *CallSite,
        old_state: SiteState,
        new_state: SiteState,
    },
    site_hot: *CallSite,
    site_invalidated: *CallSite,
    func_hot: *FunctionProfile,
    loop_hot: struct {
        profile: *FunctionProfile,
        target_pc: u32,
        backedges: u64,
    },
};

pub const Hook = struct {
    ctx: ?*anyopaque = null,
    onEventFn: ?*const fn (ctx: ?*anyopaque, trace: *Trace, event: Event) void = null,

    pub const none: Hook = .{};

    fn emit(self: Hook, trace: *Trace, event: Event) void {
        if (self.onEventFn) |f| f(self.ctx, trace, event);
    }
};

pub const Options = struct {
    hot_threshold: u64 = 256,
    hook: Hook = .none,
};

pub const Summary = struct {
    total_sites: usize = 0,
    uninitialized_sites: usize = 0,
    monomorphic_sites: usize = 0,
    polymorphic_sites: usize = 0,
    megamorphic_sites: usize = 0,
    total_hits: u64 = 0,
    fast_hits: u64 = 0,
    miss_count: u64 = 0,
    total_calls: u64 = 0,
    total_backedges: u64 = 0,

    pub fn fastHitRate(self: Summary) f64 {
        if (self.total_hits == 0) return 0;
        return @as(f64, @floatFromInt(self.fast_hits)) * 100.0 / @as(f64, @floatFromInt(self.total_hits));
    }
};

gpa: std.mem.Allocator,
gc: Gc,
options: Options,
functions: []FunctionProfile,
pc_to_site: []u32,
sites: []CallSite,

pub fn init(
    gpa: std.mem.Allocator,
    gc: Gc,
    artifact: *const Compiler.Artifact,
    options: Options,
) Gc.Error!Trace {
    return initTranslated(gpa, gc, artifact, null, options);
}

pub fn initTranslated(
    gpa: std.mem.Allocator,
    gc: Gc,
    artifact: *const Compiler.Artifact,
    sym_map: ?[]const Symbols.ResolvedSymbol,
    options: Options,
) Gc.Error!Trace {
    const func_count = 1 + artifact.functions.len;
    const functions = try gpa.alloc(FunctionProfile, func_count);
    errdefer gpa.free(functions);

    // Pass 1: count total instructions and send/send_super sites.
    var total_ops: usize = artifact.code.len;
    var total_sites: usize = countSendSites(artifact.code);
    for (artifact.functions) |f| {
        total_ops += f.code.len;
        total_sites += countSendSites(f.code);
    }

    const pc_to_site = try gpa.alloc(u32, total_ops);
    errdefer gpa.free(pc_to_site);
    @memset(pc_to_site, no_site);

    const sites = try gpa.alloc(CallSite, total_sites);
    errdefer gpa.free(sites);

    // Pass 2: populate function profiles, `pc_to_site`, and `sites`.
    var op_cursor: u32 = 0;
    var site_cursor: u32 = 0;

    functions[0] = .{
        .func_id = 0,
        .name = Symbols.wellKnown(.script),
        .site_offset = op_cursor,
        .code_len = @intCast(artifact.code.len),
    };
    populateSites(0, artifact.code, pc_to_site, sites, &op_cursor, &site_cursor);

    for (artifact.functions, 0..) |f, i| {
        const fid: u32 = @intCast(i + 1);
        functions[fid] = .{
            .func_id = fid,
            .name = if (sym_map) |m| m[f.name].id else f.name,
            .site_offset = op_cursor,
            .code_len = @intCast(f.code.len),
        };
        populateSites(fid, f.code, pc_to_site, sites, &op_cursor, &site_cursor);
    }

    std.debug.assert(op_cursor == total_ops);
    std.debug.assert(site_cursor == total_sites);

    return .{
        .gpa = gpa,
        .gc = gc,
        .options = options,
        .functions = functions,
        .pc_to_site = pc_to_site,
        .sites = sites,
    };
}

pub fn deinit(self: *Trace) void {
    for (self.sites) |*site| {
        self.clearSite(site);
    }
    self.gpa.free(self.sites);
    self.gpa.free(self.pc_to_site);
    self.gpa.free(self.functions);
}

fn countSendSites(code: []const Bytecode) usize {
    var count: usize = 0;
    for (code) |op| switch (op) {
        .send, .send_super => count += 1,
        else => {},
    };
    return count;
}

fn populateSites(
    func_id: u32,
    code: []const Bytecode,
    pc_to_site: []u32,
    sites: []CallSite,
    op_cursor: *u32,
    site_cursor: *u32,
) void {
    const base_op = op_cursor.*;
    for (code, 0..) |op, pc| {
        switch (op) {
            .send => |s| {
                const sid = site_cursor.*;
                pc_to_site[base_op + pc] = sid;
                sites[sid] = .{
                    .func_id = func_id,
                    .pc = @intCast(pc),
                    .kind = .send,
                    .argc = @intCast(@min(s.argc, std.math.maxInt(u16))),
                };
                site_cursor.* = sid + 1;
            },
            .send_super => |ss| {
                const sid = site_cursor.*;
                pc_to_site[base_op + pc] = sid;
                sites[sid] = .{
                    .func_id = func_id,
                    .pc = @intCast(pc),
                    .kind = .send_super,
                    .argc = @intCast(@min(ss.send.argc, std.math.maxInt(u16))),
                };
                site_cursor.* = sid + 1;
            },
            else => {},
        }
    }
    op_cursor.* = base_op + @as(u32, @intCast(code.len));
}

pub inline fn siteAt(self: *Trace, func_id: u32, pc: usize) ?*CallSite {
    const prof = &self.functions[func_id];
    const sid = self.pc_to_site[prof.site_offset + pc];
    if (sid == no_site) return null;
    return &self.sites[sid];
}

pub inline fn functionProfile(self: *Trace, func_id: u32) *FunctionProfile {
    return &self.functions[func_id];
}

pub inline fn recordFuncCall(self: *Trace, func_id: u32) void {
    const prof = &self.functions[func_id];
    prof.calls += 1;
    if (!prof.hot_notified and prof.calls >= self.options.hot_threshold) {
        prof.hot_notified = true;
        self.options.hook.emit(self, .{ .func_hot = prof });
    }
}

pub inline fn recordBackedge(self: *Trace, func_id: u32, target_pc: u32) void {
    const prof = &self.functions[func_id];
    prof.backedges += 1;
    if (!prof.loop_hot_notified and prof.backedges >= self.options.hot_threshold) {
        prof.loop_hot_notified = true;
        self.options.hook.emit(self, .{ .loop_hot = .{
            .profile = prof,
            .target_pc = target_pc,
            .backedges = prof.backedges,
        } });
    }
}

/// Fast-path lookup in a site's overload chain. On hit, updates hit counters and
/// bubbles hotter entries toward `chain[0]`.
pub inline fn lookup(
    self: *Trace,
    site: *CallSite,
    guard_class: *GcObject,
    class_epoch: u32,
    arg0_kind: ArgKind,
    closure_func_opt: ?u64,
) ?*const OverloadEntry {
    const len = site.len;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const entry = &site.chain[i];
        if (entry.guard_class != guard_class) continue;
        if (entry.class_epoch != class_epoch) continue;
        if (entry.arg0_kind != .any and entry.arg0_kind != arg0_kind) continue;
        if (closure_func_opt) |fid| {
            if (entry.target != .closure_func or entry.target.closure_func != fid) continue;
        }
        entry.hits += 1;
        site.total_hits += 1;
        site.fast_hits += 1;
        var ret_idx = i;
        if (i > 0 and entry.hits > site.chain[i - 1].hits) {
            const tmp = site.chain[i - 1];
            site.chain[i - 1] = site.chain[i];
            site.chain[i] = tmp;
            ret_idx = i - 1;
        }
        if (!site.hot_notified and site.total_hits >= self.options.hot_threshold) {
            site.hot_notified = true;
            self.options.hook.emit(self, .{ .site_hot = site });
        }
        return &site.chain[ret_idx];
    }
    return null;
}

/// Records a miss and (unless megamorphic) appends an overload entry to `site.chain`.
pub fn record(self: *Trace, site: *CallSite, entry_in: OverloadEntry) Gc.Error!void {
    site.miss_count += 1;
    site.total_hits += 1;

    if (site.state == .megamorphic) {
        if (!site.hot_notified and site.total_hits >= self.options.hot_threshold) {
            site.hot_notified = true;
            self.options.hook.emit(self, .{ .site_hot = site });
        }
        return;
    }

    // If existing entries came from an older `class_epoch`, invalidate and rebuild cleanly.
    if (site.len > 0 and site.chain[0].class_epoch != entry_in.class_epoch) {
        self.clearSite(site);
        const old = site.state;
        site.state = .uninitialized;
        self.options.hook.emit(self, .{ .site_invalidated = site });
        if (old != .uninitialized) {
            self.options.hook.emit(self, .{ .site_transition = .{
                .site = site,
                .old_state = old,
                .new_state = .uninitialized,
            } });
        }
    }

    // Avoid duplicating an already-present guard key (e.g. instance field shadowed a cached method).
    for (site.chain[0..site.len]) |*existing| {
        if (sameGuard(existing.*, entry_in)) {
            existing.hits += 1;
            if (!site.hot_notified and site.total_hits >= self.options.hot_threshold) {
                site.hot_notified = true;
                self.options.hook.emit(self, .{ .site_hot = site });
            }
            return;
        }
    }

    // Overflowing `max_chain_len` transitions to `megamorphic` and releases all cached GC refs.
    if (site.len >= max_chain_len) {
        const old = site.state;
        self.clearSite(site);
        site.state = .megamorphic;
        self.options.hook.emit(self, .{ .site_transition = .{
            .site = site,
            .old_state = old,
            .new_state = .megamorphic,
        } });
        if (!site.hot_notified and site.total_hits >= self.options.hot_threshold) {
            site.hot_notified = true;
            self.options.hook.emit(self, .{ .site_hot = site });
        }
        return;
    }

    var entry = entry_in;
    entry.hits = 1;
    try self.retainEntry(entry);

    site.chain[site.len] = entry;
    site.len += 1;

    const old_state = site.state;
    const new_state: SiteState = if (site.len == 1) .monomorphic else .polymorphic;
    if (old_state != new_state) {
        site.state = new_state;
        self.options.hook.emit(self, .{ .site_transition = .{
            .site = site,
            .old_state = old_state,
            .new_state = new_state,
        } });
    }
    if (!site.hot_notified and site.total_hits >= self.options.hot_threshold) {
        site.hot_notified = true;
        self.options.hook.emit(self, .{ .site_hot = site });
    }
}

fn sameGuard(a: OverloadEntry, b: OverloadEntry) bool {
    if (a.guard_class != b.guard_class) return false;
    if (a.arg0_kind != b.arg0_kind) return false;
    if (a.target == .closure_func and b.target == .closure_func) {
        return a.target.closure_func == b.target.closure_func;
    }
    return true;
}

fn retainEntry(self: *Trace, entry: OverloadEntry) Gc.Error!void {
    try self.gc.ref(self.gc.root, entry.guard_class);
    errdefer self.gc.deref(self.gc.root, entry.guard_class);

    switch (entry.target) {
        .closure => |v| try self.gc.ref(self.gc.root, v),
        .bound_target => |v| try self.gc.ref(self.gc.root, v),
        .method_getter => |v| try self.gc.ref(self.gc.root, v),
        .constructor => |c| if (c.init_method) |v| try self.gc.ref(self.gc.root, v),
        .native_method, .closure_func, .instance_field, .env_global_field => {},
    }
}

fn releaseEntry(self: *Trace, entry: OverloadEntry) void {
    switch (entry.target) {
        .closure => |v| self.gc.deref(self.gc.root, v),
        .bound_target => |v| self.gc.deref(self.gc.root, v),
        .method_getter => |v| self.gc.deref(self.gc.root, v),
        .constructor => |c| if (c.init_method) |v| self.gc.deref(self.gc.root, v),
        .native_method, .closure_func, .instance_field, .env_global_field => {},
    }
    self.gc.deref(self.gc.root, entry.guard_class);
}

fn clearSite(self: *Trace, site: *CallSite) void {
    for (site.chain[0..site.len]) |entry| {
        self.releaseEntry(entry);
    }
    site.len = 0;
}

pub fn summary(self: *const Trace) Summary {
    var out: Summary = .{ .total_sites = self.sites.len };
    for (self.sites) |site| {
        switch (site.state) {
            .uninitialized => out.uninitialized_sites += 1,
            .monomorphic => out.monomorphic_sites += 1,
            .polymorphic => out.polymorphic_sites += 1,
            .megamorphic => out.megamorphic_sites += 1,
        }
        out.total_hits += site.total_hits;
        out.fast_hits += site.fast_hits;
        out.miss_count += site.miss_count;
    }
    for (self.functions) |f| {
        out.total_calls += f.calls;
        out.total_backedges += f.backedges;
    }
    return out;
}

const testing = std.testing;
const Refcount = @import("../gc/Refcount.zig");
const Tracing = @import("../gc/Tracing.zig");

test "overload chain transitions uninit -> mono -> poly -> mega and releases GC refs" {
    const dummy_code = [_]Bytecode{
        .{ .send = .{ .dst = 0, .base = 0, .message = 0, .argc = 0 } },
    };
    const artifact: Compiler.Artifact = .{
        .code = &dummy_code,
        .constants = &.{},
        .functions = &.{},
    };

    const HookState = struct {
        transitions: usize = 0,
        hot_sites: usize = 0,
        invalidations: usize = 0,

        fn onEvent(ctx: ?*anyopaque, _: *Trace, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (event) {
                .site_transition => self.transitions += 1,
                .site_hot => self.hot_sites += 1,
                .site_invalidated => self.invalidations += 1,
                else => {},
            }
        }
    };

    var rc = Refcount.init(testing.allocator);
    defer rc.deinit();
    const g = rc.gc();

    var state: HookState = .{};
    var trace = try Trace.init(testing.allocator, g, &artifact, .{
        .hot_threshold = 4,
        .hook = .{ .ctx = &state, .onEventFn = HookState.onEvent },
    });
    defer trace.deinit();

    const site = trace.siteAt(0, 0).?;
    try testing.expectEqual(SiteState.uninitialized, site.state);

    // Create 5 distinct classes and push them through the 4-entry chain.
    var classes: [5]*GcObject = undefined;
    for (&classes) |*slot| {
        slot.* = try obj.Class.alloc(g, 0, null);
    }
    defer for (classes) |c| g.deref(null, c);

    // 1st class -> monomorphic
    try trace.record(site, .{ .guard_class = classes[0], .class_epoch = 0, .target = .instance_field });
    try testing.expectEqual(SiteState.monomorphic, site.state);
    try testing.expectEqual(@as(u64, 2), classes[0].head.gc_word);

    // Fast hit works and fires hot_site when total_hits reaches 4.
    try testing.expect(trace.lookup(site, classes[0], 0, .any, null) != null);
    try testing.expect(trace.lookup(site, classes[0], 0, .any, null) != null);
    try testing.expect(trace.lookup(site, classes[0], 0, .any, null) != null);
    try testing.expectEqual(@as(usize, 1), state.hot_sites);

    // 2nd..4th classes -> polymorphic
    try trace.record(site, .{ .guard_class = classes[1], .class_epoch = 0, .target = .instance_field });
    try testing.expectEqual(SiteState.polymorphic, site.state);
    try trace.record(site, .{ .guard_class = classes[2], .class_epoch = 0, .target = .instance_field });
    try trace.record(site, .{ .guard_class = classes[3], .class_epoch = 0, .target = .instance_field });
    try testing.expectEqual(@as(u8, 4), site.len);

    // 5th class -> megamorphic and releases all 4 cached class refs immediately.
    try trace.record(site, .{ .guard_class = classes[4], .class_epoch = 0, .target = .instance_field });
    try testing.expectEqual(SiteState.megamorphic, site.state);
    try testing.expectEqual(@as(u8, 0), site.len);
    for (classes[0..4]) |c| {
        try testing.expectEqual(@as(u64, 1), c.head.gc_word);
    }
    try testing.expectEqual(@as(usize, 3), state.transitions); // mono, poly, mega
}

test "class_epoch change invalidates site chain cleanly" {
    const dummy_code = [_]Bytecode{
        .{ .send = .{ .dst = 0, .base = 0, .message = 0, .argc = 0 } },
    };
    const artifact: Compiler.Artifact = .{
        .code = &dummy_code,
        .constants = &.{},
        .functions = &.{},
    };

    var tr = Tracing.init(testing.allocator, .{});
    defer tr.deinit();
    const g = tr.gc();

    var trace = try Trace.init(testing.allocator, g, &artifact, .{});
    defer trace.deinit();

    const cls = try obj.Class.alloc(g, 0, null);
    try g.ref(g.root, cls);
    defer g.deref(g.root, cls);

    const site = trace.siteAt(0, 0).?;
    try trace.record(site, .{ .guard_class = cls, .class_epoch = 1, .target = .instance_field });
    try testing.expect(trace.lookup(site, cls, 1, .any, null) != null);
    // Lookup at newer epoch misses.
    try testing.expect(trace.lookup(site, cls, 2, .any, null) == null);
    // Recording at epoch 2 clears old entry and rebuilds monomorphic chain.
    try trace.record(site, .{ .guard_class = cls, .class_epoch = 2, .target = .instance_field });
    try testing.expectEqual(SiteState.monomorphic, site.state);
    try testing.expectEqual(@as(u8, 1), site.len);
    try testing.expect(trace.lookup(site, cls, 2, .any, null) != null);
}

test "GC-free JitBlock executes via single C-ABI signature without calling GC" {
    const mockJitAdd = struct {
        fn run(ctx: *JitExecCtx) callconv(.c) u32 {
            // Compute R0 = R1 + R2 directly on `extern struct RawValue` without touching GC.
            const a = ctx.regs[1].data.number;
            const b = ctx.regs[2].data.number;
            ctx.regs[0] = RawValue.fromValue(.{ .number = a + b });
            ctx.resume_pc = 3;
            ctx.exit_reason = .ok;
            return @backingInt(ExitReason.ok);
        }
    }.run;

    var raw_regs = [_]RawValue{
        .nil,
        RawValue.fromValue(.{ .number = 19.5 }),
        RawValue.fromValue(.{ .number = 22.5 }),
    };
    var ctx: JitExecCtx = .{
        .regs = &raw_regs,
        .consts = &raw_regs,
    };
    const block: JitBlock = .{
        .entry = mockJitAdd,
        .meta = .{
            .func_id = 0,
            .start_pc = 0,
            .end_pc = 3,
            .approx_alloc_bytes = 0,
            .live_in_mask = 0b110,
            .live_out_mask = 0b001,
        },
    };
    try testing.expectEqual(@as(u32, 0), block.entry(&ctx));
    try testing.expectEqual(@as(u32, 3), ctx.resume_pc);
    try testing.expectEqual(@as(f64, 42.0), raw_regs[0].toValue().number);
}
