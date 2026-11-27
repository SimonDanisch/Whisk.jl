# How Whisk works

Whisk turns a Julia program into a WebAssembly module in three steps. Each uses stock
Julia as far as it goes; this document says what each step does and where Whisk has to
add something.

```
app.jl ──► julia --trim ──► image.bc.a ──► retarget ──► *.o ──► lld ──► app.wasm
           (juliac's build         (Julia's passes,          (+ runtime
            script, bitcode out)    wasm64 target)            archive)
```

Two rules shape everything:

- **Stock Julia.** The installed `julia` compiles the program; nothing in the native
  runtime is patched or hooked.
- **Julia's own runtime in the module.** The module links Julia's C runtime compiled
  for wasm, so the collector, the type system, dispatch and exceptions are the real
  ones, and an image is loaded by the same code that loads a native system image.

## 1. Image (`src/image.jl`, `src/buildscript/`)

`emit_image` starts `julia --trim --output-unopt-bc` with juliac's own build script.
The result is Julia's native system-image layout as an archive of LLVM bitcode: code
shards, the image's tables and the serialized heap. Unoptimized bitcode is still
independent enough of the host CPU to be compiled for another target.

Whisk wraps juliac's script on both ends:

- `roots.jl` adds entry points for dynamically dispatched methods (see below).
- `platform.jl` adapts the loaded modules to a runtime without their native
  libraries: JLL initializers are dropped, and every other package initializer is
  wrapped so that a failure is printed and startup continues.

### Dynamic dispatch (`src/buildscript/observe.jl`)

A trimmed image holds what the compiler can prove reachable. Targets of dynamic calls
are found by running the program: `warmup` code runs in a separate, ordinary Julia
process with `--trace-dispatch`. Two details make the trace exact:

- The warm-up runs twice and only the second run counts, so the compiler's own
  dispatches are not recorded.
- Before the second run every dispatch-cache entry is invalidated. The stock system
  image ships with about 26,000 cached dispatches, and a cache hit is not traced.

The observer applies juliac's trim patches first, so it sees the method table the
image will have. It is a process of its own because a process that writes an image
does not run package initializers (BLAS is not set up, for example), and so that no
state of the warm-up ends up in the image.

## 2. Retarget (`src/retarget.jl`, `src/passes.jl`, `src/ccall.jl`)

Each module gets the `wasm64` target and goes through Julia's pipeline
(`julia<level=3;dump_native;...>`), then Julia's GC lowering, then vectorization for
wasm SIMD. wasm64 because the image is a dump of 64-bit data structures. Modules are
compiled in parallel.

Whisk's own passes cover the places where native code generation assumes the host:

| pass | why |
|---|---|
| `strip_host_attributes!`, `retarget_multiversioning!` | functions carry the host's CPU name and features |
| `drop_host_cpu_hints!` | `pause`/`wfe` inline assembly |
| `lower_ptls!` | Julia's `LowerPTLS` emits host thread-local access; here the task pointer is loaded through the image's `jl_tls_offset` slot |
| `lower_setjmp!` | `LowerExcHandlers` names the host's `setjmp` variant; the wasm backend implements `setjmp` on wasm exception handling |
| `widen_invoke_wrappers!` | the runtime calls `invoke` pointers with four arguments, `jfptr` wrappers take three; wasm checks call types |
| `freeze_float16!` | LLVM 18's wasm backend cannot select `freeze` on `half` |
| `privatize_image_symbols!` | hidden image symbols would collide with the runtime's when linked statically |

### `ccall`

Natively a `ccall` is bound lazily through the dynamic linker. A wasm module has
none, so `bind_ccalls!` replaces each lookup whose symbol the runtime defines by the
symbol itself.

wasm checks the type of every call. The runtime's symbol index
(`src/wasmobject.jl` reads it from the runtime's object files) records the type of
every C function, and each bound call is compared with it. Differences that native
calling conventions absorb (an `int` result declared `Int`, an ignored result,
surplus arguments) are converted at the call site; anything else is a build error.
Variadic functions are listed in `VARIADIC_C_FUNCTIONS`, since a wasm type does not
show that a function is variadic.

## 3. Link (`src/link.jl`)

Julia's bundled `lld` links the objects with the runtime archive into a WASI reactor
module. Function names are kept for stack traces; DWARF only with `debuginfo = true`.

## The runtime (`substrate/`)

Julia's C sources of the exact release, compiled for wasm64:

- **Stock sources** with `patches/julia-wasm.patch` (14 hunks in 9 files, all behind
  `__wasm__` or fixing declarations). Julia's own switches do most of the work:
  `JL_DISABLE_LIBUNWIND`, `JL_HAVE_UCONTEXT`, and the fallbacks of `codegen-stubs.c`.
- **Stand-in headers** (`jlgen/`) for libraries that are not linked: libuv, signals,
  `dlfcn`, and so on. `jlgen/host_constants.jl` writes the numbers Base has baked in
  from the host (libuv's error codes, handle sizes, `open` flags), which the wasm
  side has to speak whatever its own libc uses.
- **Platform layer** (`src/whisk_*.c`): what the operating system, libuv, the JIT and
  the dynamic linker provide natively. Notable parts:
  - `whisk_processor.c`: reads the image's tables (a C port of `parse_sysimg`) and
    points the TLS slot at the runtime's task pointer.
  - `whisk_posix.c`: anonymous `mmap` on wasm memory growth, for the collector's heap.
  - `whisk_sjlj.c`: the helpers LLVM 18's setjmp lowering calls.
  - `whisk_image_roots.c`: makes all image objects roots of the collector. A trimmed
    image has almost no bindings, so objects referenced only from compiled code are
    never visited; the write barrier then never fires for them, and what they point
    to gets freed. This affects native `--trim` images as well.
  - `whisk_lbt.c`: libblastrampoline's management API for a statically linked BLAS.
  - `whisk_uv*.c`: a minimal libuv, see below.
  - `whisk_fiber.c`, `whisk_stack.s`: task switching, see below.
  - `whisk_ffi.c`, `whisk_dl.c`: foreign calls of interpreted code, see below.
- **Libraries**: wasi-libc (a wasm64 port), compiler-rt, PCRE2, utf8proc, BLIS built
  with the symbol names libblastrampoline exports, SuiteSparse's orderings.

One runtime is built per Julia release, because an image only fits the runtime of the
version that wrote it.

### The event loop

Julia's `jl_uv.c` is compiled unchanged against a libuv that has only what a wasm
module can have (`jlgen/uv.h`, `src/whisk_uv*.c`): the loop with timers and wake-ups
(`uv_async_send`), synchronous file operations over WASI, locks for one thread, and a
few queries. Sockets, pipes, terminals and processes report `UV_ENOSYS`; stdio is a
plain file, so Julia writes it synchronously.

libuv blocks in the kernel when it has nothing to do. A wasm module cannot block; the
loop calls the host import `whisk.wait(timeout)` instead, and the host resumes the
module when the timeout has passed or it delivered an event.

### Tasks

Julia switches tasks through the `ucontext` API (its `JL_HAVE_UCONTEXT` backend). A
task's stack has two parts on wasm. The C stack in linear memory is switched by
setting the `__stack_pointer` global. The wasm stack proper belongs to the engine;
`swapcontext` asks the host to suspend it and continue another one (`whisk.switch`).

`js/whisk.mjs` implements both imports with JavaScript Promise Integration: a call
made through `julia.async` runs on a suspendable stack, an import that returns a
promise suspends it, and each further Julia task is its own suspendable call of the
export `whisk_fiber_start`. A finished task's stack is unwound by an exception that
only the loader catches. Plain calls (`julia.exports`) still work as long as nothing
switches tasks or waits without limit.

### Messages

While a program waits in the event loop it is inside one call that has not returned,
so the host cannot call its exports, and one pending `julia.async` call is all there
can be. Host and program exchange byte messages instead (`src/whisk_messages.c`,
`src/host/WhiskHost.jl`): the host queues a message with two exports that touch only
the queue and a libuv wake-up flag, which is safe while the module is suspended, and
then ends the wait; a Julia task moves queued messages into a `Channel`. The other
direction is the import `whisk.post`.

### Running code that was not compiled

A trimmed image has no method source; calling a method without compiled code is a
`MissingCodeError`. An untrimmed image (`trim = :no`) keeps the source, and `link`
adds three things to its module:

- `interpreter.o` sets `--compile=min`: what has no compiled code is interpreted.
  Parsing is JuliaSyntax (Julia code in the image); lowering is flisp, which the
  runtime contains with the bytecode of the installed Julia.
- A symbol table (`src/symboltable.jl`): every function and data symbol of the
  runtime's archives with its address and wasm type, so that `ccall(:name, ...)`,
  `dlsym` and `cglobal` find by name what the linker would otherwise have dropped.
- The exported, growable function table.

The interpreter has no `ccall` natively, because Julia always compiles them. A patch
of three hunks makes it evaluate the operands and call `jl_wasm_foreigncall`
(`src/whisk_ffi.c`), which classifies the values by the C ABI for wasm, makes the call
agree with the function's actual type from the symbol table (the run-time counterpart
of `bind_ccalls!`), and calls through a trampoline. A wasm call states its callee's
type statically, so the host builds one small wasm module per signature and puts its
function into the table; nothing of the host is on the stack during the call.

Packages are loaded from source (`--compiled-modules=no`), from the module's
in-memory file system (`FileSystem` in `js/whisk.mjs`, filled from the archive that
`bundle_files` writes).

## Versions and hosts

Tied to the Julia version: the runtime sources and patch, the image format read in
`whisk_processor.c` and `whisk_image_roots.c`, the dispatch-cache layout in
`observe.jl`, juliac's build script and trim patches, and LLVM 18's setjmp ABI.

Open points:

- Julia 1.13 moves juliac's scripts to JuliaC.jl and uses LLVM 20 (a different setjmp
  ABI).
- Only Linux x86-64 hosts have been run. An image carries a little of its host: the
  `setjmp` variant, `ccall` types of platform-dependent C types.
- 128-bit integers in structs: the host and the wasm data layout may disagree on
  their alignment under LLVM 18.
- Tasks need JavaScript Promise Integration, which Safari lacks. The alternative
  there would be rewriting the module with Asyncify.
- Interpreted code is slow, and generic library code specialized on a new function
  or type is interpreted too. A JIT needs Julia's code generator and LLVM in wasm,
  emitting position-independent side modules.
- The runtime's libuv error codes and `open` flags are those of a Linux host
  (`jlgen/host_constants.jl`); an image built on another host needs its own.
