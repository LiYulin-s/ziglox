# ZigLox

A Lox implementation in Zig: tokenizer → parser → register bytecode compiler →
Smalltalk-style message-sending VM, with interchangeable reference-counting and
tracing garbage collectors.

The full official [Crafting Interpreters test suite](https://github.com/munificent/craftinginterpreters/tree/master/test)
passes under both collectors: 241 files, 189 executed, 52 compile-error cases.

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
comparisons, and `--pressure`/`--bench` to select the other corpora directly.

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
  GC-free C-ABI entry boundary; this repository exercises it from tests but
  does not include a native code generator.

## Scope

Single-script execution only: no REPL and no module loader. The language is
standard Lox (classes, closures, inheritance, `super`, `this`) with the
`System.show` / `System.clock` built-ins described in `lib/vm/Machine.zig`.

## License

MIT. See [LICENSE](LICENSE).
