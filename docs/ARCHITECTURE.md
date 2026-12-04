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

`emit_image` starts `julia --trim --output-unopt-bc` with juliac's own build script
(shipped with Julia 1.12, part of the package JuliaC from 1.13 on).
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
| `lower_setjmp!` | a `try` block names the host's `setjmp` variant; the wasm backend implements `setjmp` on wasm exception handling |
| `widen_invoke_wrappers!` | the runtime calls `invoke` pointers with four arguments, `jfptr` wrappers take three; wasm checks call types |
| `declare_runtime_functions!` | an image may name a function of the runtime through a data declaration; a wasm function's address is a table index |
| `freeze_float16!` (LLVM 18), `soften_float16!` (LLVM 20) | the wasm backend cannot select `freeze` on `half`. LLVM 20's also makes up freezes of its own and moves them onto `half` values, so there `Float16` computations are rewritten in `float` before the backend sees them (`src/float16.jl`) |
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

- **Stock sources** with `patches/julia-<minor>.patch` (17 or 18 hunks in 10 files,
  all behind `__wasm__` or fixing declarations). Julia's own switches do most of the work:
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
    Mapping a file copies it, which is exact for reading it as an array (`Mmap.mmap`);
    a shared writable mapping is refused.
  - `whisk_sjlj.c`: the helpers LLVM's setjmp lowering calls, which differ between
    LLVM 18 and LLVM 20.
  - `whisk_image_roots.c`: makes all image objects roots of the collector. A trimmed
    image has almost no bindings, so objects referenced only from compiled code are
    never visited; the write barrier then never fires for them, and what they point
    to gets freed. This affects native `--trim` images as well.
  - `whisk_lbt.c`: libblastrampoline's management API for a statically linked BLAS.
  - `whisk_uv*.c`: a minimal libuv, see below.
  - `whisk_fiber.c`, `whisk_stack.s`: task switching, see below.
  - `whisk_ffi.c`, `whisk_dl.c`: foreign calls and C callbacks of interpreted code,
    and the package images linked into the module, see below.
- **Libraries**: wasi-libc (a wasm64 port), compiler-rt, PCRE2, utf8proc, BLIS built
  with the symbol names libblastrampoline exports, LAPACK (OpenBLAS's C translation;
  its call types are made consistent by `unify-lapack.jl`), SuiteSparse's orderings,
  FreeType, GMP, MPFR, EarCut and, from Julia 1.13 on, the decoder of Zstandard. Each
  is one recipe in `build-deps.sh`, in the version the Julia release pins. A recipe
  also lists the library's variadic functions, from its headers: a call has to know
  that a function is variadic, and its wasm type does not say. C++ libraries are
  compiled against the headers of libc++, without exceptions; `libwhiskcxx.a` has the
  little of its runtime that header-only use still calls (allocation).

One runtime is built per Julia release, because an image only fits the runtime of the
version that wrote it, and each with the LLVM of that release: objects of two LLVM
versions do not link with each other. What is built for a release is in
`substrate/work/<release>`.

### The event loop

Julia's `jl_uv.c` is compiled unchanged against a libuv that has only what a wasm
module can have (`jlgen/uv.h`, `src/whisk_uv*.c`):

- the loop with timers and wake-ups (`uv_async_send`), locks for one thread, and a
  few queries;
- file operations over WASI. Each runs inside its call; one with a callback gets its
  result from the loop on the next turn;
- pipes inside the process (`whisk_uv_pipe.c`): what one task writes another reads.
  That is `Pipe()`, and `redirect_stdout` into one: `dup2` of a pipe onto descriptor
  1 or 2 is a table entry that `uv_fs_write` consults;
- file change notifications (`whisk_uv_fs_event.c`). Nothing tells a wasm module that
  a file changed, so while a watcher is started the loop compares the watched path
  with what it saw last, at most every 50 ms. The file system gives every change a
  time of its own, so that no change is missed.

Sockets, terminals and processes report `UV_ENOSYS`; stdio is a plain file, so Julia
writes it synchronously.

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
`lib/WhiskHost`): the host queues a message with two exports that touch only
the queue and a libuv wake-up flag, which is safe while the module is suspended, and
then ends the wait; a Julia task moves queued messages into a `Channel`. The other
direction is the import `whisk.post`.

What a page loads by URL (scripts, style sheets, fonts) goes another way:
`WhiskHost.object_url(bytes, mime)` hands the bytes to the import `whisk.url`, which
returns an object URL of the browser. The module runs in a worker, and the page of
that worker can load such a URL like any other.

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

`@cfunction` is the same problem in the other direction, and solved the same way
(`jl_wasm_cfunction`): the host builds a wasm function of the type C calls it with. It
stores its arguments on the C stack and calls the runtime, which boxes them, calls
the Julia function and returns the result through the same slots.

### Package images (`src/packages.jl`, `src/files.jl`)

One image with everything in it does not scale: emitting Makie that way takes more
memory than a workstation has, and any change builds all of it again. So packages are
compiled the way Julia compiles them, each on its own, against a base image:

1. The base image is the program given to `build` (for a notebook: Julia and an entry
   point that evaluates text). It is emitted as bitcode and as native objects in one
   compile, so both describe the same serialized heap. The native half is linked into
   a system image for the host.
2. Julia's own `Base.Precompilation.precompilepkgs` runs with that system image. One
   function is replaced in the precompiling processes (`buildscript/bitcode.jl`):
   `Base.create_expr_cache` also passes `--output-unopt-bc`, so each package leaves
   its bitcode next to its cache file. Nothing else differs from `using` a package
   natively: extensions, precompile workloads and artifacts work as they do there.
3. Each package's bitcode is retargeted like the base image, with the image's own
   symbols prefixed by the package (`privatize_image_symbols!`), and all of them are
   linked into the module. A table (`whisk_images`) maps the path of each package's
   library to its image.
4. In the module Julia's loader runs unchanged (`--compiled-modules=existing`). It
   finds the cache file in the module's file system, checks it against the sources,
   and opens the package's library: `jl_dlopen` answers from the table, and
   `jl_restore_package_image_from_file` restores the image from memory.

The cache files travel in the archive that `bundle_files` writes, with their trailing
checksums rewritten for the placeholder that stands in for the library. Files from the
archive carry the modification time of one second after 1970, which Julia accepts for
any source file (the Nix store has it too); the real times cannot survive the trip.
The archive also holds the artifacts the packages name: the files of data artifacts
(fonts, images), and an empty directory for a JLL package's artifact, whose libraries
are either part of the runtime or absent. A package whose `__init__` fails for a
missing library is reported and stays loaded (one hunk of the patch); calling into
the library then raises an error that names the function.

Bonito, WGLMakie and BonitoBook together are about 330 package images: 12 minutes to
build the first time, 834 MB of module, and `using WGLMakie` takes 5 s in the module.

What runs compiled in such a module is what the package images hold: the packages'
own methods as their precompile workloads specialized them. Anything else is
interpreted, so a program has to see to it that its own paths were compiled. A
precompile workload does that where it can run. It cannot evaluate code into other
modules (Julia forbids that while a package is precompiled), which rules out running a
notebook. The notebook example therefore runs its notebooks in an ordinary process
under `observe_compilation`, and its package compiles the recorded
`precompile(Tuple{...})` statements into its own image. Julia stores a method instance
compiled during a package's precompilation in that package's image, whichever package
the method belongs to. A call that the native compiler makes part of a function
defined in a notebook leaves no statement of its own; such calls are repeated at top
level in the recorded notebook.

## A site of Bonito apps (`src/site.jl`, `ext/WhiskBonitoExt`)

`export_site(script, folder)` makes a static site of a plain Bonito app file: the Julia
side of the apps runs in the page. Whisk itself does not depend on Bonito; the build is
its Bonito extension, and Bonito comes from the script's project. The page side is
Bonito's: with its preference `page_connection` set, a session's frontend is the page that
hosts the module (`Bonito.PageConnection`), its messages go over the module's message
channel, and its assets are object URLs (`Bonito.serve_page`, `Bonito.PageHost`).

1. **The script is read natively.** Its last value is an `App` or `Routes`; the packages
   it loads are what the site's program depends on.
2. **Two packages are written** to the build directory: `WhiskApp` reads the script at
   its top level, into a module of its own, and `WhiskAppCompiled` loads it and serves an
   app to the page (`serve(route)`). They are built in an environment that is the
   project's with these two and WhiskHost added, and with `page_connection` set, so every
   package is compiled for sessions whose frontend is a page.
3. **What the apps compile is recorded.** A process of that environment serves every app
   to a page that is not there, with Bonito's own precompile workload
   (`Bonito.serve_workload`): every widget is operated, and what a package puts into the
   page plays its part (WGLMakie shows its figures). The methods Julia compiles on the
   way (`observe_compilation`) become `precompile` statements in `WhiskAppCompiled`, and
   so part of its image. A recording is kept while `WhiskApp` still has the compiled form
   it left.
4. **The module is built** with the packages, as in [Package images](#package-images-srcpackagesjl-srcfilesjl),
   and run once up to `using WhiskAppCompiled` (`snapshot`, in Electron's Node). Its
   memory, file system and the functions its host made are published; a page continues
   from there instead of loading the packages.
5. **The pages are written** by `Bonito.export_static`, with a connection
   (`SiteConnection`) whose `Bonito.page_html` is `Whisk.write_page`: Bonito's export
   without a connection (the app as a still copy, figures included), with the script that
   starts the module (`boot.js`) as the first script of the page. It shows the copy paled
   and the progress of the download, and the app that Julia renders takes its place.

Each step says how long it took, and one whose inputs have not changed is not repeated.

## Versions and hosts

Tied to the Julia version: the runtime sources and patch, the image format read in
`whisk_processor.c` and `whisk_image_roots.c` and the way the runtime finds an image
(`whisk_dl.c`), the dispatch-cache layout in `observe.jl`, juliac's build script and
trim patches, the passes of Julia's intrinsic lowering (`INTRINSIC_LOWERING`), and what
comes with the LLVM version: the setjmp ABI, the width of function table indices
(32 bits from LLVM 18, 64 bits from LLVM 20; the loader handles both) and the handling
of `Float16`. In the platform layer the differences are `#if JULIA_VERSION_MINOR >= 13`
sections; in Julia code, constants chosen by `VERSION`.

So there is one runtime per Julia release, and `Runtime()` looks for the one of the
running Julia (`src/runtime.jl`): a build in the checkout (`substrate/dist/<release>`),
else the artifact `runtime-<release>` of `Artifacts.toml`, a lazy artifact that Julia
downloads once. `substrate/package.jl` packs a build as that archive. A release without
a runtime is an error that names the releases which have one.

Open points:

- Julia 1.14 (LLVM 23) has not been tried.
- Only Linux x86-64 hosts have been run. An image carries a little of its host: the
  `setjmp` variant, `ccall` types of platform-dependent C types.
- 128-bit integers in structs: the host and the wasm data layout may disagree on
  their alignment under LLVM 18.
- Tasks need JavaScript Promise Integration, which Safari lacks. The alternative
  there would be rewriting the module with Asyncify.
- Interpreted code is slow, and generic library code specialized on a new function
  or type is interpreted too, unless the module has the compiler (`compiler = true`:
  Julia's code generator and LLVM in wasm, each compiled function a small module of its
  own that shares the memory and the table).
- A C function made by `@cfunction` in interpreted code is never freed. For a named
  function that is one per use; `@cfunction($closure, ...)` makes one per closure.
- The runtime's libuv error codes and `open` flags are those of a Linux host
  (`jlgen/host_constants.jl`); an image built on another host needs its own.
