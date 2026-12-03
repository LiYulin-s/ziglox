//! First-class runtime object environment, core class hierarchy, host I/O
//! adapters (`Output`, `Clock`, `Loader`), and module cache for `ziglox`.
//!
//! All VM object, class, method, field, and global operations accept `Symbol`
//! (`u32`) directly; string spellings cross only the explicit symbol reflection
//! methods (`intern`, `lookupSymbol`, `symbolSpelling`).

const std = @import("std");
const parse = @import("../parse.zig");
const bytecode = @import("../bytecode.zig");
const Symbols = @import("../Symbols.zig");
const value_mod = @import("../value.zig");
const Machine = @import("Machine.zig");
const Trace = @import("Trace.zig");
const Unit = @import("Unit.zig");
const builtins = @import("builtins.zig");
const obj = @import("object.zig");

const Symbol = bytecode.Symbol;
const Compiler = bytecode.Compiler;
const Gc = value_mod.Gc;
const GcObject = value_mod.GcObject;
const Value = value_mod.Value;
const Class = obj.Class;
const Instance = obj.Instance;
const NativeMethod = obj.NativeMethod;
const GcTable = obj.GcTable;

const Environment = @This();

pub const Output = builtins.Output;
pub const Clock = builtins.Clock;

/// Native method signature. Returned `.heap` values transfer 1 caller-owned RC reference.
pub const NativeFn = *const fn (vm: *Machine, receiver: Value, args: []const Value) Machine.Error!Value;

/// Declarative method descriptor keyed by `Symbol`.
pub const NativeMethodDef = struct {
    selector: Symbol,
    func: NativeFn,
};

/// Core runtime value classes owned by `Environment` for O(1) `classOf` & PIC guard dispatch,
/// and bound by fixed `Symbol` in `global_object`.
pub const BuiltinClass = enum {
    object,
    nil,
    boolean,
    numeric,
    number,
    integer,
    symbol,
    string,
    class,
    closure,
    bound_method,
    native_method,
    module,

    pub inline fn sym(self: BuiltinClass) Symbol {
        return Symbols.wellKnown(switch (self) {
            .object => .object,
            .nil => .nil,
            .boolean => .boolean,
            .numeric => .numeric,
            .number => .number,
            .integer => .integer,
            .symbol => .symbol,
            .string => .string,
            .class => .class,
            .closure => .closure,
            .bound_method => .bound_method,
            .native_method => .native_method,
            .module => .module,
        });
    }
};

/// Pluggable module source loader used by `import(path)`.
pub const Loader = struct {
    pub const Error = error{
        FileNotFound,
        ReadFailed,
    } || std.mem.Allocator.Error;

    ctx: ?*anyopaque = null,
    loadFn: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, resolved_path: []const u8) Error![]u8 = noneLoad,

    pub const none: Loader = .{};

    pub fn load(self: Loader, gpa: std.mem.Allocator, resolved_path: []const u8) Error![]u8 {
        return self.loadFn(self.ctx, gpa, resolved_path);
    }

    fn noneLoad(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) Error![]u8 {
        return error.FileNotFound;
    }

    /// Filesystem-backed module loader using `std.Io` and a base directory (defaults to CWD).
    pub const Filesystem = struct {
        io: std.Io,
        base_dir: std.Io.Dir = .cwd(),
        max_bytes: usize = 16 * 1024 * 1024,

        pub fn loader(self: *const Filesystem) Loader {
            return .{ .ctx = @constCast(self), .loadFn = readFs };
        }

        fn readFs(ctx: ?*anyopaque, gpa: std.mem.Allocator, resolved_path: []const u8) Error![]u8 {
            const self: *const Filesystem = @ptrCast(@alignCast(ctx.?));
            return self.base_dir.readFileAlloc(self.io, resolved_path, gpa, .limited(self.max_bytes)) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.FileNotFound, error.IsDir, error.NotDir => error.FileNotFound,
                else => error.ReadFailed,
            };
        }
    };

    /// In-memory virtual file map for deterministic unit testing of `import(path)`.
    pub const MemoryMap = struct {
        gpa: std.mem.Allocator,
        files: std.StringHashMapUnmanaged([]const u8) = .empty,

        pub fn init(gpa: std.mem.Allocator) MemoryMap {
            return .{ .gpa = gpa };
        }

        pub fn deinit(self: *MemoryMap) void {
            self.files.deinit(self.gpa);
        }

        pub fn put(self: *MemoryMap, path: []const u8, source: []const u8) std.mem.Allocator.Error!void {
            try self.files.put(self.gpa, path, source);
        }

        pub fn loader(self: *const MemoryMap) Loader {
            return .{ .ctx = @constCast(self), .loadFn = readMem };
        }

        fn readMem(ctx: ?*anyopaque, gpa: std.mem.Allocator, resolved_path: []const u8) Error![]u8 {
            const self: *const MemoryMap = @ptrCast(@alignCast(ctx.?));
            const src = self.files.get(resolved_path) orelse return error.FileNotFound;
            return gpa.dupe(u8, src);
        }
    };
};

pub const Options = struct {
    output: Output = .discard,
    clock: Clock = .default,
    loader: Loader = .none,
};

pub const ModuleState = union(enum) {
    loading,
    loaded: *GcObject,
};

pub const SourceError = parse.Tokenizer.Error || parse.Parser.Error || Compiler.Error || Gc.Error;

gpa: std.mem.Allocator,
gc: Gc,
output: Output,
clock: Clock,
loader: Loader,
/// Incremented on every method table mutation; guards cached PIC chains and JIT blocks.
class_epoch: u32 = 0,

symbols: Symbols,
classes: std.EnumArray(BuiltinClass, *GcObject),
global_object: *GcObject,

units: std.ArrayList(*Unit) = .empty,
modules: std.StringHashMapUnmanaged(ModuleState) = .empty,
owned_module_keys: std.ArrayList([]u8) = .empty,
/// Formatted human-readable diagnostic from the most recent failed `import` / `eval`.
last_diagnostic: ?[]u8 = null,
/// Set if an error unwind failed with OOM while closing a heap upvalue; subsequent
/// executions refuse to run rather than exposing silently nil-corrupted closures.
poisoned: bool = false,

/// Initializes a minimal core `Environment` with core value classes (`Object`, `Number`,
/// `String`, ...) bound in `global_object` and core language operators installed,
/// without `print`, `clock`, `System`, or `import`.
pub fn initBare(gpa: std.mem.Allocator, gc: Gc, options: Options) Gc.Error!Environment {
    var self: Environment = blk: {
        var symbols = try Symbols.init(gpa);
        errdefer symbols.deinit(gpa);

        var classes = try initCoreClasses(gc);
        errdefer deinitCoreClasses(gc, &classes);

        const global_object = try allocRootedInstance(gc, classes.get(.object));

        break :blk .{
            .gpa = gpa,
            .gc = gc,
            .output = options.output,
            .clock = options.clock,
            .loader = options.loader,
            .symbols = symbols,
            .classes = classes,
            .global_object = global_object,
        };
    };
    errdefer self.deinit();

    // Expose all core classes directly in the global namespace by their fixed Symbol IDs.
    for (std.enums.values(BuiltinClass)) |kind| {
        try self.defineGlobal(kind.sym(), .{ .heap = self.classes.get(kind) });
    }

    try builtins.installCoreOperators(&self);
    self.class_epoch = 0;
    return self;
}

/// Initializes a standard Lox `Environment` with core classes, operators,
/// `Object.print`, global `clock` and `import`, and the `System` module.
pub fn init(gpa: std.mem.Allocator, gc: Gc, options: Options) Gc.Error!Environment {
    var self = try initBare(gpa, gc, options);
    errdefer self.deinit();

    try builtins.installStdlib(&self);
    self.class_epoch = 0;
    return self;
}

pub fn deinit(self: *Environment) void {
    if (self.last_diagnostic) |msg| self.gpa.free(msg);

    var mod_it = self.modules.valueIterator();
    while (mod_it.next()) |state| {
        switch (state.*) {
            .loading => {},
            .loaded => |mod_val| self.gc.deref(self.gc.root, mod_val),
        }
    }
    self.modules.deinit(self.gpa);
    for (self.owned_module_keys.items) |k| self.gpa.free(k);
    self.owned_module_keys.deinit(self.gpa);

    for (self.units.items) |u| u.deinit(self.gpa);
    self.units.deinit(self.gpa);

    self.symbols.deinit(self.gpa);
    self.gc.deref(self.gc.root, self.global_object);
    deinitCoreClasses(self.gc, &self.classes);
}

fn initCoreClasses(gc: Gc) Gc.Error!std.EnumArray(BuiltinClass, *GcObject) {
    var classes: std.EnumArray(BuiltinClass, *GcObject) = undefined;
    var count: usize = 0;
    errdefer {
        while (count > 0) {
            count -= 1;
            gc.deref(gc.root, classes.values[count]);
        }
    }
    for (std.enums.values(BuiltinClass), 0..) |kind, i| {
        const super: ?*GcObject = switch (kind) {
            .object => null,
            .number, .integer => classes.get(.numeric),
            else => classes.get(.object),
        };
        classes.set(kind, try allocRootedClass(gc, kind.sym(), super));
        count = i + 1;
    }
    return classes;
}

fn deinitCoreClasses(gc: Gc, classes: *std.EnumArray(BuiltinClass, *GcObject)) void {
    var i = classes.values.len;
    while (i > 0) {
        i -= 1;
        gc.deref(gc.root, classes.values[i]);
    }
}

fn allocRootedClass(gc: Gc, cls_sym: Symbol, superclass: ?*GcObject) Gc.Error!*GcObject {
    const cls = try Class.alloc(gc, cls_sym, superclass);
    errdefer gc.deref(null, cls);
    try gc.ref(gc.root, cls);
    gc.deref(null, cls);
    return cls;
}

fn allocRootedInstance(gc: Gc, class_obj: *GcObject) Gc.Error!*GcObject {
    const inst = try Instance.alloc(gc, class_obj);
    errdefer gc.deref(null, inst);
    try gc.ref(gc.root, inst);
    gc.deref(null, inst);
    return inst;
}

// ============================================================================
// Symbol Reflection Boundary (the sole string <-> Symbol conversion surface)
// ============================================================================

/// Interns `spelling` in this environment's `Symbols` table.
pub fn intern(self: *Environment, spelling: []const u8) std.mem.Allocator.Error!Symbol {
    return self.symbols.intern(self.gpa, spelling);
}

/// Looks up an existing `Symbol` by `spelling`, if already interned.
pub fn lookupSymbol(self: *const Environment, spelling: []const u8) ?Symbol {
    return self.symbols.lookup(spelling);
}

/// Returns the reflection spelling for `sym`.
pub fn symbolSpelling(self: *const Environment, sym: Symbol) []const u8 {
    return self.symbols.spelling(sym);
}

// ============================================================================
// Symbol-Keyed Object, Class, Module, and Global Operations
// ============================================================================

/// Returns the `*GcObject` handle for a core built-in `Class`.
pub inline fn builtinClass(self: *const Environment, kind: BuiltinClass) *GcObject {
    return self.classes.get(kind);
}

/// Registers (or replaces) a native method under `selector` on `class_obj`.
pub fn registerMethod(self: *Environment, class_obj: *GcObject, selector: Symbol, func: NativeFn) Gc.Error!void {
    std.debug.assert(class_obj.head.kind == .object and obj.tagOf(class_obj) == .class);
    const nm = try NativeMethod.alloc(self.gc, @ptrCast(func));
    errdefer self.gc.deref(null, nm);
    try GcTable.put(self.gc, class_obj, &class_obj.as(Class).methods, selector, .{ .heap = nm });
    self.gc.deref(null, nm);
    self.class_epoch +%= 1;
}

/// Registers a batch of native methods on `class_obj`.
pub fn registerMethods(self: *Environment, class_obj: *GcObject, methods: []const NativeMethodDef) Gc.Error!void {
    for (methods) |m| {
        try self.registerMethod(class_obj, m.selector, m.func);
    }
}

/// Convenience wrapper registering a native method directly on `Object`
/// (reachable both in global scope and on every value via inheritance).
pub fn registerObjectMethod(self: *Environment, selector: Symbol, func: NativeFn) Gc.Error!void {
    return self.registerMethod(self.builtinClass(.object), selector, func);
}

/// Creates a GC-managed native `Class` inheriting from `superclass orelse Object`
/// and registers `methods` on it. Returns 1 caller-owned RC reference.
pub fn createNativeClass(
    self: *Environment,
    cls_sym: Symbol,
    superclass: ?*GcObject,
    methods: []const NativeMethodDef,
) Gc.Error!*GcObject {
    const cls = try Class.alloc(self.gc, cls_sym, superclass orelse self.builtinClass(.object));
    errdefer self.gc.deref(null, cls);
    try self.registerMethods(cls, methods);
    return cls;
}

/// Creates a native `Class`, binds it into global scope under `cls_sym`, and
/// returns a borrowed `*GcObject` handle.
pub fn defineNativeClass(
    self: *Environment,
    cls_sym: Symbol,
    superclass: ?*GcObject,
    methods: []const NativeMethodDef,
) Gc.Error!*GcObject {
    const cls = try self.createNativeClass(cls_sym, superclass, methods);
    defer self.gc.deref(null, cls);
    try self.defineGlobal(cls_sym, .{ .heap = cls });
    return cls;
}

/// Creates a native singleton module (a `Class` and one `Instance` of it),
/// binds the instance into global scope under `mod_sym`, and returns a borrowed `*GcObject` handle.
pub fn defineNativeModule(
    self: *Environment,
    mod_sym: Symbol,
    methods: []const NativeMethodDef,
) Gc.Error!*GcObject {
    const cls = try self.createNativeClass(mod_sym, null, methods);
    defer self.gc.deref(null, cls);
    const inst = try Instance.alloc(self.gc, cls);
    defer self.gc.deref(null, inst);
    try self.defineGlobal(mod_sym, .{ .heap = inst });
    return inst;
}

/// Sets a field keyed by `field` on an `Instance` object.
pub inline fn setField(self: *Environment, inst_obj: *GcObject, field: Symbol, value: Value) Gc.Error!void {
    std.debug.assert(inst_obj.head.kind == .object and obj.tagOf(inst_obj) == .instance);
    try GcTable.put(self.gc, inst_obj, &inst_obj.as(Instance).fields, field, value);
}

/// Reads a field keyed by `field` from an `Instance` object, if set.
pub inline fn getField(_: *const Environment, inst_obj: *GcObject, field: Symbol) ?Value {
    std.debug.assert(inst_obj.head.kind == .object and obj.tagOf(inst_obj) == .instance);
    return GcTable.get(inst_obj.as(Instance).fields, field);
}

/// Defines or overwrites a field on `global_object` (visible as a global variable in Lox).
pub inline fn defineGlobal(self: *Environment, sym: Symbol, value: Value) Gc.Error!void {
    return self.setField(self.global_object, sym, value);
}

/// Binds a global native function directly on `global_object` (without polluting `Object`).
pub fn defineGlobalNative(self: *Environment, sym: Symbol, func: NativeFn) Gc.Error!void {
    const nm = try NativeMethod.alloc(self.gc, @ptrCast(func));
    defer self.gc.deref(null, nm);
    try self.defineGlobal(sym, .{ .heap = nm });
}

/// Reads a global field from `global_object`, if defined.
pub inline fn getGlobal(self: *const Environment, sym: Symbol) ?Value {
    return self.getField(self.global_object, sym);
}

/// Formats `value` to `self.output` using standard Lox representation.
pub fn formatValue(self: *Environment, value: Value) std.mem.Allocator.Error!void {
    return builtins.formatValue(self, value);
}

/// Links a pre-compiled `Artifact` + `Symbols` into a `Unit` owned by `self`.
pub fn linkArtifact(
    self: *Environment,
    artifact: *const Compiler.Artifact,
    source_symbols: *const Symbols,
    origin_path: ?[]const u8,
    global_object: *GcObject,
    trace_options: ?Trace.Options,
) Gc.Error!*Unit {
    const origin_dir: ?[]const u8 = if (origin_path) |p| std.Io.Dir.path.dirname(p) else null;
    return self.linkArtifactWithDir(artifact, source_symbols, origin_dir, global_object, 1, trace_options);
}

pub fn linkArtifactWithDir(
    self: *Environment,
    artifact: *const Compiler.Artifact,
    source_symbols: *const Symbols,
    origin_dir: ?[]const u8,
    global_object: *GcObject,
    min_script_regs: usize,
    trace_options: ?Trace.Options,
) Gc.Error!*Unit {
    try self.units.ensureUnusedCapacity(self.gpa, 1);
    const id: u32 = @intCast(self.units.items.len);
    const unit = try Unit.link(
        self.gpa,
        self.gc,
        &self.symbols,
        id,
        artifact,
        source_symbols,
        global_object,
        origin_dir,
        min_script_regs,
        trace_options,
    );
    self.units.appendAssumeCapacity(unit);
    return unit;
}

/// Tokenizes, parses, compiles (directly against `self.symbols`), and links `source`.
pub fn compileSource(
    self: *Environment,
    source: []const u8,
    origin_path: ?[]const u8,
    global_object: *GcObject,
    trace_options: ?Trace.Options,
) SourceError!*Unit {
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var tokenizer: parse.Tokenizer = .init(source);
    const tokens = try tokenizer.tokenize(a);
    var parser: parse.Parser = .initWithSymbolAllocator(a, self.gpa, tokens, &self.symbols);
    const stmts = try parser.parse();
    const artifact = try Compiler.compileWithSymbolAllocator(a, self.gpa, stmts, &self.symbols);

    return self.linkArtifact(&artifact, &self.symbols, origin_path, global_object, trace_options);
}

/// Compiles an imported module's source, recording a formatted diagnostic on failure.
pub fn compileModuleSource(
    self: *Environment,
    source: []const u8,
    resolved_path: []const u8,
    module_object: *GcObject,
    trace_options: ?Trace.Options,
) Machine.Error!*Unit {
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var tokenizer: parse.Tokenizer = .init(source);
    const tokens = tokenizer.tokenize(a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnexpectedCharacter, error.UnterminatedString => {
            try self.recordParseDiagnostic(resolved_path, tokenizer.diagnostic, @errorName(err));
            return error.ImportError;
        },
    };

    var parser: parse.Parser = .initWithSymbolAllocator(a, self.gpa, tokens, &self.symbols);
    const stmts = parser.parse() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => {
            try self.recordParseDiagnostic(resolved_path, parser.diagnostic, @errorName(err));
            return error.ImportError;
        },
    };

    const artifact = Compiler.compileWithSymbolAllocator(a, self.gpa, stmts, &self.symbols) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try self.setDiagnostic("{s}: compile error: {s}", .{ resolved_path, @errorName(err) });
            return error.ImportError;
        },
    };

    return self.linkArtifact(&artifact, &self.symbols, resolved_path, module_object, trace_options);
}

/// Compiles dynamic code for `eval`, `instance_eval`, or `class_eval`, recording a
/// formatted diagnostic on failure and returning `error.EvalError`.
pub fn compileEvalSource(
    self: *Environment,
    source: []const u8,
    label: []const u8,
    origin_dir: ?[]const u8,
    global_object: *GcObject,
    compile_opts: Compiler.CompileOptions,
    trace_options: ?Trace.Options,
) Machine.Error!*Unit {
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var tokenizer: parse.Tokenizer = .init(source);
    const tokens = tokenizer.tokenize(a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnexpectedCharacter, error.UnterminatedString => {
            try self.recordParseDiagnostic(label, tokenizer.diagnostic, @errorName(err));
            return error.EvalError;
        },
    };

    var parser: parse.Parser = .initWithSymbolAllocator(a, self.gpa, tokens, &self.symbols);
    parser.allow_trailing_expr = true;
    parser.allow_method_shorthand = (compile_opts.mode == .class_eval);
    const stmts = parser.parse() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => {
            try self.recordParseDiagnostic(label, parser.diagnostic, @errorName(err));
            return error.EvalError;
        },
    };

    const artifact = Compiler.compileWithOptions(a, self.gpa, stmts, &self.symbols, compile_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try self.setDiagnostic("{s}: compile error: {s}", .{ label, @errorName(err) });
            return error.EvalError;
        },
    };

    const min_regs: usize = if (compile_opts.mode == .class_eval and compile_opts.has_superclass) 2 else 1;
    return self.linkArtifactWithDir(&artifact, &self.symbols, origin_dir, global_object, min_regs, trace_options);
}

/// Normalizes `(importer_dir, specifier)` into a canonical module cache key.
pub fn resolveModulePath(
    self: *const Environment,
    importer_dir: ?[]const u8,
    specifier: []const u8,
) std.mem.Allocator.Error![]u8 {
    return if (importer_dir) |d|
        std.Io.Dir.path.resolveAlloc(self.gpa, &.{ d, specifier })
    else
        std.Io.Dir.path.resolveAlloc(self.gpa, &.{specifier});
}

/// Marks `canonical_path` as `.loading` in the module table (if not already present).
pub fn beginModuleLoad(self: *Environment, canonical_path: []const u8) std.mem.Allocator.Error!bool {
    if (self.modules.contains(canonical_path)) return false;
    const key = try self.gpa.dupe(u8, canonical_path);
    errdefer self.gpa.free(key);
    try self.owned_module_keys.append(self.gpa, key);
    errdefer _ = self.owned_module_keys.pop();
    try self.modules.put(self.gpa, key, .loading);
    return true;
}

pub fn finishModuleLoad(self: *Environment, canonical_path: []const u8, mod_obj: *GcObject) Gc.Error!void {
    const entry = self.modules.getPtr(canonical_path) orelse return;
    try self.gc.ref(self.gc.root, mod_obj);
    if (entry.* == .loaded) {
        self.gc.deref(self.gc.root, entry.loaded);
    }
    entry.* = .{ .loaded = mod_obj };
}

pub fn abortModuleLoad(self: *Environment, canonical_path: []const u8) void {
    if (self.modules.get(canonical_path)) |state| {
        if (state == .loading) {
            _ = self.modules.remove(canonical_path);
        }
    }
}

pub fn setDiagnostic(self: *Environment, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!void {
    const formatted = try std.fmt.allocPrint(self.gpa, fmt, args);
    if (self.last_diagnostic) |old| self.gpa.free(old);
    self.last_diagnostic = formatted;
}

fn recordParseDiagnostic(
    self: *Environment,
    path: []const u8,
    diagnostic: ?parse.Diagnostic,
    fallback: []const u8,
) std.mem.Allocator.Error!void {
    const diag = diagnostic orelse {
        return self.setDiagnostic("{s}: error: {s}", .{ path, fallback });
    };

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(self.gpa);

    const header = try std.fmt.allocPrint(self.gpa, "{s}:{d}:{d}: error: ", .{
        path,
        diag.position.line,
        diag.position.column,
    });
    defer self.gpa.free(header);
    try buf.appendSlice(self.gpa, header);

    switch (diag.item) {
        .unexpected_character => |byte| {
            const msg = try std.fmt.allocPrint(self.gpa, "unexpected character '{c}'", .{byte});
            defer self.gpa.free(msg);
            try buf.appendSlice(self.gpa, msg);
        },
        .unterminated_string => try buf.appendSlice(self.gpa, "unterminated string"),
        .unexpected_token => |unexpected| {
            try buf.appendSlice(self.gpa, "expected ");
            for (unexpected.expected, 0..) |tag, i| {
                if (i != 0) try buf.appendSlice(self.gpa, " or ");
                try buf.appendSlice(self.gpa, @tagName(tag));
            }
            const tail = try std.fmt.allocPrint(self.gpa, ", found {s} '{s}'", .{
                @tagName(unexpected.found.tag),
                unexpected.found.lexeme,
            });
            defer self.gpa.free(tail);
            try buf.appendSlice(self.gpa, tail);
        },
        .invalid_assignment_target => try buf.appendSlice(self.gpa, "invalid assignment target"),
        .integer_overflow => |tok| {
            const msg = try std.fmt.allocPrint(self.gpa, "integer literal '{s}' overflows i64", .{tok.lexeme});
            defer self.gpa.free(msg);
            try buf.appendSlice(self.gpa, msg);
        },
    }

    const owned = try buf.toOwnedSlice(self.gpa);
    if (self.last_diagnostic) |old| self.gpa.free(old);
    self.last_diagnostic = owned;
}
