# ZigLox

A Lox implementation in Zig: tokenizer → parser → register bytecode compiler →
Smalltalk-style message-sending VM, with interchangeable reference-counting and
tracing garbage collectors.

241 cases from the official [Crafting Interpreters test suite](https://github.com/munificent/craftinginterpreters/tree/master/test)
(out of 265 files under `tests/lox/`, skipping `benchmark/`, `expressions/`,
`scanning/`, and five clox byte-width `limit/` cases while keeping
`limit/stack_overflow.lox`), plus the ZigLox extension suite under `tests/ext/`,
pass under both collectors. The suite runner (`tests/lox_suite.zig`) verifies
compile/runtime pass-or-fail phase and captured `stdout` rather than exact
Crafting Interpreters error messages or line numbers; exact `Machine.Error`
variants are covered by Zig unit tests in `lib/vm/tests.zig`.

## Requirements

- Zig 0.17.1 (see `minimum_zig_version` in `build.zig.zon`)

## Quick start

```sh
zig build
./zig-out/bin/ziglox examples/hello.lox
# or
zig build run -- examples/fib.lox
```

```
Usage: ziglox [options] <script.lox>

Options:
  --gc=refcount|tracing  Garbage collector backend (default: refcount)
  --threshold=<bytes>    Initial tracing GC threshold (default: 65536)
  --no-trace             Disable selector-trace fast paths
  -h, --help             Print this help
```

Parse errors are reported with `file:line:column`; runtime errors name the VM
error and exit with status 1.

## Tests and benchmarks

```sh
zig build test                 # unit tests (parser, compiler, both GCs, VM)
zig build test-lox             # official Lox suite under both GC backends
zig build test-lox -- --verbose
zig build bench                # tests/lox/benchmark under both GC backends
zig build pressure             # tests/pressure workloads, with timing comparison
```

The suite runner accepts `--no-trace` to disable the trace fast path for A/B
comparisons, `--ext` to run only `tests/ext/*.lox`, and `--pressure`/`--bench`
to select the other corpora directly.

## Layout

| Path | Contents |
|------|----------|
| `lib/parse/` | Zero-copy tokenizer and recursive-descent parser producing an AST, plus positioned diagnostics. |
| `lib/bytecode/` | Compiler from AST to register bytecode. Operators, calls, and property access all become message sends; property selectors are synthesized as `.name` / `=name`. |
| `lib/vm/` | Register machine, frames, heap object layouts, and the side-channel trace (per-site overload chains, hotspot counters, JIT injection points). |
| `lib/value/` | 16-byte `Value` header/payload layout, the `Gc` vtable interface, and the string pool. |
| `lib/gc/` | `Refcount` (immediate reclamation) and `Tracing` (mark-and-sweep with safepoint-triggered collections) behind the same `Gc` interface. |
| `src/main.zig` | Command-line runner. |
| `tests/lox_suite.zig` | Official-suite, benchmark, and pressure harness. |

## Design notes

- **Register VM.** A method enters with its receiver in `R0` and parameters in
  `R1...`; the compiler assigns stack slots to registers and resolves lexical
  upvalues at compile time.
- **Unified message dispatch.** Every runtime value belongs to a GC-managed
  class. Arithmetic, comparison, calls, and properties are all sends, so the
  built-in classes and user classes follow the same lookup path.
- **Pluggable collection.** The VM only sees `Gc` (`alloc`, `ref`, `deref`,
  `safepoint`, `copy`, `internString`, `collect`). Both collectors share the
  `Value` layout and object layouts; caller-established safepoints define when
  tracing may run.
- **Trace side channel.** `Trace` indexes a side table by `(func_id, pc)` and
  keeps up to four overload-chain entries per send site before degrading to
  megamorphic. It never mutates compiled bytecode. `JitBlock` defines a
  GC-free C-ABI entry boundary with a five-state `ExitReason` protocol; this
  repository exercises it from tests and does not yet wire a native code
  generator into the VM (`build.zig` exposes a standalone `mir` build step).

## Scope

Script execution (no REPL) covering standard Lox (classes, closures,
inheritance, `super`, `this`) plus ZigLox extensions:

- **Modules & metaprogramming.** `import(path)` with isolated `Module` scopes,
  relative resolution, and cycle detection (`src/main.zig` installs
  `Loader.Filesystem`); `eval`, `Object.instance_eval`, and `Class.class_eval`.
- **Core types & dispatch.** 64-bit `Integer` literals (`1i`), `:symbol`
  literals, `method_missing`, `Object.print`, `System.show` / `System.clock`
  (defined in `lib/vm/builtins.zig`), and built-in core classes exposed in
  global scope.
- **Known semantics & lifecycle notes.**
  - Direct unqualified global calls `f(args)` lower to sending selector `f` to
    the global object *after* evaluating arguments (so `Object` methods and
    global `method_missing` work uniformly), whereas `(f)(args)` evaluates `f`
    before arguments; this intentionally diverges from standard Lox if argument
    expressions reassign `f`.
  - Linked `Unit`s (including dynamic `eval` / `instance_eval` / `class_eval`)
    stay owned by `Environment` until `Environment.deinit()` so escaped
    closures remain valid; long-lived embedding hosts should bound dynamic code
    generation per environment.
  - `Refcount.collect()` is a no-op; reference cycles are reclaimed on
    `Refcount.deinit()`.

## License

MIT. See [LICENSE](LICENSE).
