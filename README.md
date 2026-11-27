# Whisk

Whisk compiles Julia programs to WebAssembly modules that run Julia's own runtime:
the real garbage collector, type system, dispatch and exceptions, compiled from Julia's
C sources. A module is one `.wasm` file that boots in a few tens of milliseconds in a
browser, a worker or node.

```julia
using Whisk
Whisk.build("app.jl", "out"; exports = ["add"])      # -> out/app.wasm
```

```julia
# app.jl
Base.@ccallable add(a::Int64, b::Int64)::Int64 = a + b
```

```js
import { instantiate } from './js/whisk.mjs';
const julia = await instantiate(await (await fetch('app.wasm')).arrayBuffer());
julia.exports.add(3n, 4n);                           // 7n
```

## How it works

Whisk does not have a compiler of its own. It uses the Julia you have installed:

1. `julia --trim` compiles the program ahead of time, exactly as `juliac` does, but
   writes LLVM bitcode instead of a native object.
2. Each bitcode module is given the wasm64 target and run through Julia's own
   optimization and GC-lowering passes, then compiled by Julia's LLVM.
3. The objects are linked by the `lld` that ships with Julia against a prebuilt wasm
   build of Julia's C runtime.

[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) describes each step and the places where
Whisk has to step in.

## Entry points and dynamic dispatch

Entry points are the program's `Base.@ccallable` functions; `exports` lists the ones the
host may call. The image is trimmed: it contains what the compiler can prove reachable
from the entry points. Calls it cannot resolve (through untyped containers,
`invokelatest`, callbacks stored as `Any`) need their targets named. `warmup` does that
by running the program:

```julia
Whisk.build("app.jl", "out"; exports = ["solve"], warmup = "solve(10, 4)")
```

The warm-up code runs in a Julia process of its own, and every method it reaches by
dynamic dispatch is compiled into the module.

## Calling C

A `ccall` is bound when the module is built, to the function of that name in the
runtime. The runtime contains Julia's C runtime and libc, PCRE2, utf8proc, a BLAS
(BLIS), LAPACK and SuiteSparse's ordering libraries (AMD, CAMD, COLAMD, CCOLAMD). Every bound
call is checked against the C function's actual type; an `Int` declared for a C `int`
is converted, anything that cannot be made to fit is an error at build time. A `ccall`
of a function the runtime does not have compiles, and raises an error naming the
function if it is executed.

## Tasks and events

Julia tasks (`@async`, `Channel`, `Timer`, `sleep`) each run on a wasm stack of their
own, and Julia's event loop waits in the host's. Both need a call that can stop in the
middle, which a plain call into a wasm module cannot. `julia.async` has every export as
a function that returns a promise and may do so:

```js
julia.exports.add(3n, 4n);              // plain call: fastest, cannot switch tasks or wait
await julia.async.simulate(1000n);      // may run other tasks, sleep, wait for timers
```

This uses JavaScript Promise Integration (`WebAssembly.Suspending`). It was run on
node 26 (V8); Safari does not have it. A task switch costs about 2 µs.

A program that keeps running (a notebook kernel, a user interface) is started once
and then exchanges messages with the page. `src/host/WhiskHost.jl` is the Julia side:

```julia
include("WhiskHost.jl")
Base.@ccallable function serve()::Cint
    for message in WhiskHost.messages()          # waits; tasks and timers keep running
        WhiskHost.post(reply_to(message))
    end
    return 0
end
```

```js
const julia = await instantiate(wasm, { onmessage: (bytes) => show(bytes) });
julia.async.serve();          // runs until the page closes
julia.post(bytes);            // at any time
```

[examples/bonito](examples/bonito) uses this to run a [Bonito](https://github.com/SimonDanisch/Bonito.jl)
app without a server: the app's Julia side is in the module, and Bonito's connection
to its page is this message channel in place of a websocket.

## Running code the module was not built with

With `trim = :no` the image is the whole Julia system image, with the source of every
method. Such a module parses and evaluates Julia code at run time:

```julia
Whisk.build("cell.jl", "out"; exports = ["whisk_eval"], trim = :no)   # out/cell.wasm, out/cell.tar
```

[test/apps/cell.jl](test/apps/cell.jl) is a complete example: a function that
evaluates source text and returns what a REPL would print.

- Code that was compiled into the image runs at full speed. New code runs in Julia's
  interpreter, which is slow (microseconds per statement): fine for glue, not for
  number crunching. There is no JIT yet.
- `ccall` works in interpreted code too: the module keeps every function of the
  runtime findable by name.
- The module has a file system, in memory. `build` writes an archive with the sources
  of the standard libraries and the project's environment, which the host unpacks
  into it; `using Dates` then loads the library from source.

```js
import { instantiate, FileSystem } from './js/whisk.mjs';
const files = new FileSystem();
files.unpack(new Uint8Array(await (await fetch('cell.tar')).arrayBuffer()));
const julia = await instantiate(wasmBytes, { files });
```

The module is about 190 MB (40 MB gzip), starts in a quarter of a second in node and
well under a second in a browser, and takes two minutes to build.

[examples/notebook](examples/notebook) is a page with cells evaluated this way, in a
worker. Packages named when it is built are part of the image, and a `warmup` decides
what runs compiled: Julia records what it compiles for that code, and the same methods
are compiled into the module.

## Running in a worker

```js
import { JuliaWorker } from './js/whisk.mjs';
const julia = new JuliaWorker(wasmBytes);
const x = await julia.call('solve', [10n, 4n], { array: Float64Array, length: 100 });
```

`julia.latest(name, result)` gives a function for input that changes continuously (a
slider): while a call is running it keeps only the newest request.

## Example: an LP solver in the browser

[examples/hems](examples/hems) optimizes a week of home energy use with
[Tulip.jl](https://github.com/ds4dm/Tulip.jl), unmodified, on every slider move.
`examples/hems/page.jl` builds the page as one HTML file.

| | native Julia 1.12 | wasm (node 26) |
|---|---|---|
| solve, median of 30 | 22 ms | 25 ms |
| start | | 28 ms |
| module size | | 9.7 MB (1.4 MB gzip) |
| build | | about 30 s |

## Status

Works with Julia 1.12.7 on Linux x86-64. Other hosts and Julia 1.13+ are planned; the
design has no host-specific parts, but nothing else has been run yet.

Not available in a module yet:

- a compiler at run time: new code is interpreted (untrimmed images) or an error
  (trimmed ones)
- CHOLMOD, GMP/MPFR (`BigInt`, `BigFloat`), libcurl
- sockets, pipes, child processes, more than one thread
- `@cfunction` and `llvmcall` in interpreted code
- engines without JavaScript Promise Integration (Safari) can only make plain calls

A module needs a WebAssembly engine with memory64, exception handling and SIMD.
The tests run on node 26.

## Tests

```julia
include("test/runtests.jl")        # needs node on the PATH
```

Each test compiles a program, runs it under node and compares the results with the
same code run natively.

## The runtime

`substrate/` holds what is needed to build the wasm runtime for a Julia release: the
scripts, a small patch to Julia's sources and the platform layer. The runtime is not
distributed yet, so for now it has to be built once, on Linux, with the toolchain that
comes as Julia packages (`Clang_jll`, `LLVM_jll`):

```sh
cd substrate
julia --project=<env with Clang_jll and LLVM_jll> toolchain.jl   # locate the toolchain
./build-wasi-libc64.sh      # libc
./build-compiler-rt.sh      # compiler support routines
./fetch-julia-src.sh        # Julia's C sources of the version in JULIA_VERSION
jlgen/gen.sh                # generated headers
./build-deps.sh             # PCRE2, utf8proc, SuiteSparse orderings, BLIS, LAPACK bitcode
julia --project=.. unify-lapack.jl   # LAPACK: consistent call types, then liblapack.a
./build64.sh                # the runtime, into dist/<version>/
```

The result holds nothing specific to the machine that built it. It is meant to ship as
a prebuilt artifact per Julia release, so that using Whisk needs no C toolchain.
