//! Self-contained linked execution unit (`Unit`) for a Lox script or imported module.
//!
//! Deep-copies bytecode streams and upvalue descriptors into an internal arena,
//! pre-decodes `Symbols` into target `Environment.symbols` (sharing `Environment.symbols.resolved`
//! directly when compiled against the same pool), materializes and roots
//! constant pool slots in `gc.root`, and retains the unit's `global_object`.
//!
//! Linked units remain owned by `Environment` until `Environment.deinit()` so
//! closures escaping from scripts, modules, or dynamic `eval` remain valid.

const std = @import("std");
const bytecode = @import("../bytecode.zig");
const Symbols = @import("../Symbols.zig");
const value_mod = @import("../value.zig");
const Frame = @import("Frame.zig");
const Trace = @import("Trace.zig");

const Symbol = bytecode.Symbol;
const Bytecode = bytecode.Bytecode;
const Compiler = bytecode.Compiler;
const Gc = value_mod.Gc;
const GcObject = value_mod.GcObject;
const Value = value_mod.Value;
const RawValue = value_mod.RawValue;

const Unit = @This();

pub const Function = struct {
    name: Symbol,
    arity: u32,
    reg_count: usize,
    upvalues: []const Compiler.UpvalueDesc,
    code: []const Bytecode,
};

id: u32,
arena: std.heap.ArenaAllocator,
gc: Gc,
global_object: *GcObject,
/// Directory containing this unit's source file (`null` for anonymous/CWD scripts),
/// used as the base directory for relative `import(...)` calls inside this unit.
source_dir: ?[]const u8,
script_code: []const Bytecode,
script_regs: usize,
functions: []const Function,
/// Per-unit symbol translation table when linked from an external `Symbols` pool;
/// `null` when compiled directly against `Environment.symbols` (uses `env.symbols.resolved`).
sym_map: ?[]const Symbols.ResolvedSymbol = null,
constants: []Value,
raw_consts: []RawValue,
materialized_consts: usize = 0,
owned_trace: ?Trace = null,
external_trace: ?*Trace = null,

pub inline fn closureKey(unit_id: u32, func_index: u32) u64 {
    return (@as(u64, unit_id) << 32) | @as(u64, func_index);
}

pub inline fn trace(self: *Unit) ?*Trace {
    if (self.external_trace) |ext| return ext;
    if (self.owned_trace) |*owned| return owned;
    return null;
}

pub inline fn resolveSymbol(self: *const Unit, env_symbols: *const Symbols, sym: Symbol) Symbols.ResolvedSymbol {
    if (self.sym_map) |m| return m[sym];
    return env_symbols.resolved.items[sym];
}

pub fn link(
    gpa: std.mem.Allocator,
    gc: Gc,
    env_symbols: *Symbols,
    id: u32,
    artifact: *const Compiler.Artifact,
    source_symbols: *const Symbols,
    global_object: *GcObject,
    origin_dir: ?[]const u8,
    min_script_regs: usize,
    trace_options: ?Trace.Options,
) Gc.Error!*Unit {
    const self = try gpa.create(Unit);
    errdefer gpa.destroy(self);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const source_dir: ?[]const u8 = if (origin_dir) |d|
        try a.dupe(u8, d)
    else
        null;

    const sym_map: ?[]const Symbols.ResolvedSymbol = if (env_symbols == source_symbols) blk: {
        try env_symbols.syncResolved(gpa);
        break :blk null;
    } else try env_symbols.resolvePool(gpa, a, source_symbols);
    const script_code = try a.dupe(Bytecode, artifact.code);
    const script_regs = Frame.maxRegisterCount(script_code, min_script_regs);

    const functions = try a.alloc(Function, artifact.functions.len);
    for (artifact.functions, 0..) |f, i| {
        const fn_code = try a.dupe(Bytecode, f.code);
        const fn_upvalues = try a.dupe(Compiler.UpvalueDesc, f.upvalues);
        functions[i] = .{
            .name = if (sym_map) |m| m[f.name].id else f.name,
            .arity = f.arity,
            .reg_count = Frame.maxRegisterCount(fn_code, f.arity + 1),
            .upvalues = fn_upvalues,
            .code = fn_code,
        };
    }

    const constants = try a.alloc(Value, artifact.constants.len);
    const raw_consts = try a.alloc(RawValue, artifact.constants.len);

    try gc.ref(gc.root, global_object);

    self.* = .{
        .id = id,
        .arena = arena,
        .gc = gc,
        .global_object = global_object,
        .source_dir = source_dir,
        .script_code = script_code,
        .script_regs = script_regs,
        .functions = functions,
        .sym_map = sym_map,
        .constants = constants,
        .raw_consts = raw_consts,
    };
    errdefer {
        for (self.constants[0..self.materialized_consts]) |val| {
            if (val == .heap) gc.deref(gc.root, val.heap);
        }
        gc.deref(gc.root, global_object);
    }

    for (artifact.constants, 0..) |c, i| {
        constants[i] = switch (c) {
            .nil => .nil,
            .boolean => |b| .{ .boolean = b },
            .integer => |n| .{ .integer = n },
            .number => |n| .{ .number = n },
            .symbol => |sym| .{ .symbol = if (sym_map) |m| m[sym].id else sym },
            .string => |bytes| blk: {
                const s = try gc.internString(bytes);
                errdefer gc.deref(null, s);
                try gc.ref(gc.root, s);
                gc.deref(null, s);
                break :blk .{ .heap = s };
            },
        };
        raw_consts[i] = RawValue.fromValue(constants[i]);
        self.materialized_consts = i + 1;
    }

    if (trace_options) |opts| {
        self.owned_trace = try Trace.initTranslated(gpa, gc, artifact, sym_map, opts);
    }

    return self;
}

pub fn deinit(self: *Unit, gpa: std.mem.Allocator) void {
    if (self.owned_trace) |*t| t.deinit();
    for (self.constants[0..self.materialized_consts]) |val| {
        if (val == .heap) self.gc.deref(self.gc.root, val.heap);
    }
    self.gc.deref(self.gc.root, self.global_object);
    self.arena.deinit();
    gpa.destroy(self);
}
