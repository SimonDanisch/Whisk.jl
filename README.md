# Whisk

[![CI](https://github.com/SimonDanisch/Whisk.jl/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/SimonDanisch/Whisk.jl/actions/workflows/ci.yml)

[Try the browser demos](https://simondanisch.github.io/Whisk.jl/).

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
import { instantiate } from './whisk.mjs';           // out/whisk.mjs, written by the build
const julia = await instantiate(await (await fetch('app.wasm')).arrayBuffer());
julia.exports.add(3n, 4n);                           // 7n
```

## Installation

```julia
using Pkg
Pkg.add(url = "https://github.com/SimonDanisch/Whisk.jl")
```

Whisk's native build uses Julia 1.12.7, 1.13.4 or 1.13.5 on Linux x86-64. The
[BonitoBook example](#example-a-notebook-with-plots) also has a portable build using
Julia 1.12.7. The wasm build of Julia's runtime is downloaded the first time a
module is built (5 MB), and the linker is the `lld` that comes with Julia. Where a module
runs outside a browser, for a [snapshot](#starting-from-a-snapshot) or the tests, it runs
in the Node of Electron, which comes with Whisk as a package (`Electron_jll`). A module runs
in Chrome and Edge from version 137, in node 26 and in Electron 38. It needs 64-bit WebAssembly memory
and JavaScript Promise Integration. Firefox has both from version 153 on and starts
the pages, but is not supported yet: a reader found it grinding to a halt there, and
the pages say so in Firefox. Safari has neither.

A program that talks to its page itself (see [Tasks and events](#tasks-and-events))
uses WhiskHost, which is in the same repository; a site of Bonito apps gets it from
the build:

```julia
Pkg.add(url = "https://github.com/SimonDanisch/Whisk.jl", subdir = "lib/WhiskHost")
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

A call with argument types that neither the compiler nor the warm-up found fails. With
`fallback = true`, every method the module uses is also compiled for arguments of any
type, and such a call runs that slower version instead. The module gets about three times
as large, so this is for programs whose warm-up cannot cover what their users do.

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
and then exchanges messages with the page. `lib/WhiskHost` is the Julia side, a
package that is also one file to include:

```julia
include("lib/WhiskHost/src/WhiskHost.jl")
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

What a page loads by URL (scripts, style sheets, fonts) the program publishes with
`WhiskHost.object_url(bytes, mime)`, which returns a URL of the browser's.

[Bonito](https://github.com/SimonDanisch/Bonito.jl) builds on both to run an app without
a server. With its preference `wasm` set, a session's frontend is the page
that hosts the module (`Bonito.WasmConnection`): Bonito's messages go over the message
channel in place of a websocket, and its assets are object URLs.
`Bonito.serve(app, Bonito.WasmHost(WhiskHost))`
is the program of such a module; see the next section for the build that makes a site
of an app.

## Bonito apps as a static site

An app file is a plain Bonito app, nothing in it is about Whisk. Its last value is an
`App`, or `Routes` for a site of several pages:

```julia
# app.jl
using Bonito, WGLMakie

App() do
    size = Bonito.Slider(2:30)
    DOM.div(size, scatter(rand(Point2f, 100); markersize = size.value))
end
```

The site is built from outside:

```sh
julia --project -e 'using Whisk; Whisk.export_site("app.jl", "site")'
```

writes `site/`: a page for every route, the loader, and the module with the files it
reads, compressed and in parts that any static host serves. The pages of a site share
the module. Add Whisk and Bonito 5.4 or newer to the app's project.
[examples/makie-app](examples/makie-app) is this with a few more widgets
(online at <https://simondanisch.github.io/Whisk.jl/app/>), and
[examples/bonito](examples/bonito) an app without a figure.

You can also call Bonito's exporter from the app's Julia file:

```julia
using Bonito, Whisk

app = App() do session
    slider = Slider(1:10)
    dom = DOM.div(slider, map(x -> "Squared: " * string(x^2), session, slider.value))
    Bonito.record_states(session, dom)
end

Bonito.export_static("site", app; connection = Bonito.WasmConnection())
```

Save the example in a Julia source file. To point the exporter at a separate
source file returning an `App` or `Routes`, use `Whisk.WASMSession("app.jl")`
as the connection.
The browser recreates the app from that source. Whisk bundles source files included
by literal paths under the app directory. Supply other files opened by Julia with
`Whisk.WASMSession(; files = ["local.csv" => "/data/local.csv"])`. The callback code runs
with Whisk's runtime and its supported libraries.

For interactions beyond the widgets found by `record_states`, pass
`precompile_workload = warmup!` to `export_static`. Define or import `warmup!`
in the app's source. Whisk calls `warmup!(session)` after exercising the widgets
and records the Julia methods it compiles.

On Linux x86-64, Whisk builds package images with native Julia by default. The
portable exporter uses the Julia 1.12 bootstrap to compile package images in
WebAssembly and link them into the published module.
To select a development bootstrap explicitly, pass
`Whisk.WASMSession(; bootstrap = "/path/to/bootstrap")`. When Whisk selects
the portable exporter by default, it also checks `WHISK_BOOTSTRAP_DIR`.
Use `Whisk.prepare_bootstrap` to prepare a bootstrap from a Linux x86-64 kernel
build with standard-library images.

- **Everything interactive runs in the page.** Observables and the Julia code that
  reacts to them run in the module: when a slider moves, the page computes and draws
  the answer, with no server behind it.
- **The script is the program.** It is read once more while the module is built, into
  a package of its own, so what it computes at top level is computed then and is part
  of the module. It should not do at top level what a build should not do.
- **Widget interactions guide precompilation.** During a Wasm export,
  `record_states` finds the widgets in the DOM. The build moves sliders, selects
  dropdown options and presses buttons. Packages can supply their own interactions,
  such as WGLMakie drawing a figure and moving the pointer across it. Whisk compiles
  the recorded methods into the module, and the browser computes each widget's
  result when the reader interacts with it.
- **The page starts where the build stopped.** Most of what such a page does before
  it shows anything is loading the app's packages, seconds with Makie, in every visit.
  The build does that once: it runs the module in node up to there and publishes the
  state it is in ([a snapshot](#starting-from-a-snapshot)), and the page continues from
  it. The example's page arrives after 3.5 s that way, where it took 9 to 10.
- **The page is there at once.** Until Julia runs, a page is what Bonito exports
  without a connection: the app as a still copy, figures included. It is shown paled,
  with the progress of the download below it, and the app that Julia renders takes its
  place when Julia has started.
- **Builds are incremental.** The first export of a project compiles every package the
  app loads to WebAssembly (a quarter of an hour with Makie); after that an export
  takes a minute or two, and each step says how long it took. An export that changes
  nothing records, links, snapshots and compresses nothing again. What is reused is
  kept in `Whisk.builddir()`, or where `builddir` says.
- **What the build did not see is interpreted**, a branch that only some input takes,
  for instance. `compiler = true` puts Julia's compiler into the pages for that, see
  [Compiling in the module](#compiling-in-the-module).

A package whose app runs in a module has its interactions compiled by its own precompile
workload, `Bonito.serve_workload(app)` in an environment where Bonito's `wasm`
is set, and its module is built like the one of the notebook below. What a package puts
into a page that only does its work when the page says so (a figure that Julia sends
once the page has reported the size of its canvas) plays its part in such a workload
with `Bonito.register_page_player!`, as WGLMakie does.

### Figures of RayMakie

This is work in progress, on development branches of the packages involved (Makie,
Mantle, Lava and Hikari), and it is being moved to Bonito's `WasmConnection` above: [examples/raymakie](examples/raymakie) does not build on this
branch yet. The figure is drawn by Julia in the page, on the GPU of whoever opens it:
RayMakie renders on a WebGPU device of the page (Mantle), its kernels are Julia
functions that Lava compiles to WGSL. A kernel the build did not see is compiled in the
page, by the module's own compiler and LLVM, which is why such a module is built with
`compiler = true`.

## Running code the module was not built with

With `trim = :no` the image is the whole Julia system image, with the source of every
method. Such a module parses and evaluates Julia code at run time:

```julia
Whisk.build("cell.jl", "out"; exports = ["whisk_eval"], trim = :no)   # out/cell.wasm, out/cell.tar
```

[test/apps/cell.jl](test/apps/cell.jl) is a complete example: a function that
evaluates source text and returns what a REPL would print. `Whisk.kernel()` is the same
as a program that comes with Whisk, for modules whose own program is a package.

- Code that was compiled into the image runs at full speed. New code runs in Julia's
  interpreter, which is some hundred times slower than compiled code: fine for glue,
  not for number crunching. A module built with `compiler = true` compiles it instead,
  see [Compiling in the module](#compiling-in-the-module).
- `ccall` and `@cfunction` work in interpreted code too: the module keeps every
  function of the runtime findable by name.
- The module has a file system, in memory. `build` writes an archive with the sources
  of the standard libraries and the project's environment, which the host unpacks
  into it; `using Statistics` then loads the library from source. Files can be mapped
  (`Mmap.mmap`) and watched (`FileWatching`).

```js
import { instantiate, FileSystem } from './whisk.mjs';
const files = new FileSystem();
files.unpack(new Uint8Array(await (await fetch('cell.tar')).arrayBuffer()));
const julia = await instantiate(wasmBytes, { files });
```

The module is about 190 MB (40 MB gzip), starts in a quarter of a second in node and
well under a second in a browser, and takes two minutes to build.

[examples/notebook](examples/notebook) is a page with cells evaluated this way, in a
worker. A `warmup` decides what runs compiled: Julia records what it compiles for that
code, and the same methods are compiled into the module.

### Compiling in the module

With `compiler = true` the module contains Julia's code generator and LLVM:

```julia
Whisk.build("cell.jl", "out"; exports = ["whisk_eval"], trim = :no, compiler = true)
```

Code that the image has no compiled version of is then compiled by Julia's own
compiler: inferred, optimized by Julia's and LLVM's passes, and turned into WebAssembly
by LLVM's own backend, all inside the module. Each piece of compiled code is loaded as
a small wasm module of its own that shares the memory, the function table and the
stack of the running one, so it calls the runtime and the image's code directly, and
they call it.

| | interpreted | compiled in the module | native Julia |
|---|---|---|---|
| `fib(25)` | 58 ms | 0.70 ms | 0.27 ms |
| Mandelbrot set, 100 × 100 points | 502 ms | 0.76 ms | 0.36 ms |
| sum of 10⁶ square roots | 872 ms | 2.3 ms | 1.6 ms |

(node 26, the best of seven runs; the functions are typed into a module built from
[test/apps/cell.jl](test/apps/cell.jl).)

Compiling takes longer in a module than natively, since LLVM is itself running as
WebAssembly, and much of what a program calls once or twice is not worth it. So a
method is interpreted first and compiled when it has a loop, or when it has been
called 30 times. `ccall(:whisk_compile_after, Cvoid, (UInt64,), n)` sets that number;
with 0 every method is compiled on its first call, as Julia does natively.

What it costs: the module grows by 36 MB (10 MB gzip), and a function is slow until it
is compiled, which takes a few milliseconds for a small one and seconds for a plot of
a kind nobody compiled ahead of time. What a `warmup` or a package's precompilation
compiled into the module is not compiled again.

The LLVM of such a module is there for Julia programs too. [LLVM.jl](https://github.com/JuliaLLVM/LLVM.jl)
looks the functions of LLVM's C interface up by name, natively in LLVM's library and
here in the module, which has them and LLVM.jl's own additions: with `packages =
["LLVM"]`, `using LLVM` builds IR in the module, runs LLVM's passes over it and compiles
it. WebAssembly is the one target that LLVM has.

### Packages

```julia
Whisk.build(Whisk.kernel(), "out"; exports = ["whisk_eval"], trim = :no,
            packages = ["Bonito", "WGLMakie"])
```

`packages` are compiled as Julia compiles them: each one on its own, by Julia's
precompilation, with its precompile workload. The module holds their package images,
and `using WGLMakie` in the module loads them the way native Julia loads a cache file,
in seconds. The packages come from the active project; their dependencies are
included. A change to one package rebuilds that package and what depends on it.

What runs compiled in such a module is what the packages compiled when they were
precompiled: their precompile workloads. Code that no workload ran is interpreted,
which shows: a plot of a kind Makie's workload does not make takes seconds instead of
milliseconds. A page closes that gap for what it does itself by running it natively
once and compiling what Julia compiled for it (`Whisk.observe_compilation`). The
export of a Bonito app does that by itself; the notebook example below does it with a
`workload.jl` of its own, because the widgets and figures of a notebook are made by
its cells.

`files` adds files of the host to the module's file system: data, the program's own
sources (`"host/path" => "/path/in/module"`), caches that a package keeps in the depot.
The artifacts the packages name are included, except native libraries: a JLL package
loads, and calling its library raises an error unless the runtime has that library.

### Starting from a snapshot

Loading package images is work: Julia checks every method of an image against all that
is loaded, and restores its types and method tables. A module with Makie spends three
to five seconds on `using` before its program does anything, in every visit of the
page. `Whisk.snapshot` runs the module once, in Electron's Node (`Whisk.node()`), up to
the end of a program you give it, and writes the state it is in then; a module that is started from that state
continues there, without starting the runtime and without loading anything:

```julia
wasm = Whisk.build(Whisk.kernel(), "out"; exports = ["whisk_eval", "malloc", "free"], trim = :no,
                   packages = ["MyProgram"])
started = Whisk.snapshot(wasm, "using MyProgram")
names = Whisk.publish(started, "site")
```

```js
new JuliaWorker(parts(names.wasm), {
  files: parts(names.files),
  snapshot: { memory: parts(names.memory), made: names.made },
});
```

The snapshot is the module's memory after the program, its file system, and the list
of the functions its host had made for it (what interpreted code needs to call C, and
code that Julia compiled in the module). The module itself is published without its
data, which the memory holds. That is a larger download than the module alone, by
about a sixth: the memory also has what loading created. Its parts are compressed
each on their own (`publish` with `apart`), so that the loader can decompress several
at a time, in workers, straight into the module's memory.

Engines take a module of up to a gigabyte (V8), and a module with many packages is
larger than that with its data, the package images. `snapshot` therefore gives the
engine the module and its data apart (`Whisk.separate_data`): what is published is code and
a memory either way, so such a module runs like any other.

A snapshot can be taken where nothing is going on: no Julia task waits for anything,
and no file is open. A program that continues from one finds everything as the
snapshot's program left it, the state of the random number generators included, so it
should call `Random.seed!()` first. The export of a Bonito app and the notebook example
both start from a snapshot taken after their `using`.

## Example: a notebook with plots

[examples/bonitobook](examples/bonitobook) is
[BonitoBook](https://github.com/SimonDanisch/BonitoBook.jl) with
[WGLMakie](https://docs.makie.org) on a static page: the editor, the evaluation of
the cells and Makie run in the module, and the plots are drawn with WebGL. Its notebook
runs when the page opens: a Julia set that follows two sliders, an animated surface, a
reaction-diffusion simulation, LAPACK, and timings taken in your browser. The page has
the compiler in it (`compiler = true`): what a reader writes in a cell is compiled
there. It is online at <https://simondanisch.github.io/Whisk.jl/bonitobook/> (272 MB;
Chrome or Edge 137 or newer). The [Pages workflow](.github/workflows/pages.yml)
builds the demo on pull requests and publishes it when run from `main`.

[Makie Lab](https://simondanisch.github.io/Whisk.jl/makie-lab/) uses the same
BonitoBook runtime. Ask about the Makie documentation to get a notebook with
rendered Markdown and Julia cells you can edit and run. The Qwen model and Julia
start when the page loads. The first visit downloads model weights from Hugging
Face and the Julia runtime. The browser reuses the saved files on reload.
The model has 32-, 64-, and 128-lane WebGPU graphs that share the same weights and
cached documentation. The page measures the GPU's subgroup width at startup.
The [MantleToolbox WebGPU gallery](https://simondanisch.github.io/MantleToolbox.jl/)
has more Mantle demos.

Use Julia 1.12.7 for this example. From a checkout of Whisk, start Julia with
`julia --project=examples/bonitobook` and run the following.

```julia
using Pkg
Pkg.instantiate()
include("examples/bonitobook/build.jl")
build_book_page("site"; compiler = true)   # then serve the directory with any static file server
```

The [BonitoBook portability workflow](.github/workflows/bonitobook-portability.yml)
exercises this build and runs the notebook in Electron on Linux, macOS and Windows.
It also tests the portable build on Linux x86-64.

The online page is built from this repository by the workflow
[pages.yml](.github/workflows/pages.yml).

| | |
|---|---|
| module | 883 MB, about 330 package images and the compiler |
| files | 131 MB |
| the site: both compressed, in parts of 20 MB | 272 MB, and 19 MB for the page until Julia runs |
| first build | 12 minutes (6 of them Julia's precompilation) |
| the notebook as a still copy | 0.4 s after the page is opened (Chromium 140, files from localhost) |
| the notebook from Julia, with its cells run | 10.5 s |
| a function typed into a cell | compiled in milliseconds, then at the speed of compiled code: 160 000 points of the Mandelbrot set in 28 ms |
| a plot of a kind the notebook does not make | 1 to 7 s the first time |
| all cells of the notebook, four plots among them | 2.1 s |
| a plot follows a slider | 50 ms |

The demo is a Bonito `App` from [app.jl](examples/bonitobook/app.jl). Its build
calls `Bonito.export_static` with a Wasm connection and the optional workload
from [workload.jl](examples/bonitobook/workload.jl). During export, Whisk
records the Julia methods used by the default widget interactions and then
by the extra notebook workload, including cell reruns and completions.

Until Julia runs, the page is the notebook as a still copy, results and figures
included: the build runs its cells natively and writes what Bonito exports without a
connection, with the script that starts Julia (`Whisk.write_page`). In the page,
Julia runs the cells before it renders the notebook, so what takes the copy's place has
the same results at the same places, and the reader stays where they had scrolled to.

## Hosting

A module is one file, and any static file server will do. A large one is better
served compressed and in parts: hosts limit the size of a file (100 MB in a GitHub
repository, 25 MB on Cloudflare Pages), and few compress WebAssembly.

```julia
Whisk.publish("out/kernel.wasm", "site")     # site/kernel.wasm.gz.000, ..., kernel.wasm.parts.json
Whisk.publish("out/kernel.tar", "site")
```

```js
import { JuliaWorker, parts } from './whisk.mjs';
const julia = new JuliaWorker(parts('kernel.wasm.parts.json'), {
  files: parts('kernel.tar.parts.json'),
  progress: (received, total) => show(received / total),
});
```

The loader requests the parts side by side, and decompresses and compiles the module
while they arrive. A part whose download fails on the way is downloaded again, up to
four times: when the connection ends, when the server answers that it cannot just now,
and when nothing has arrived for 15 seconds, for which a page would otherwise wait
without end.

A page that is opened again downloads only the two lists. The list gives every part
its SHA-256, and the loader keeps the parts it downloaded in the browser's Cache
Storage under that hash: for all tabs of the site, for as long as the browser keeps the
site's storage, and whatever the host's caching headers say (GitHub Pages lets a file
count as fresh for ten minutes). After a new version is published, the parts that did
not change are still read from there, and the earlier versions of the others are
removed. A download is checked against its hash before it is used.

## Running in a worker

```js
import { JuliaWorker } from './whisk.mjs';
const julia = new JuliaWorker(wasmBytes);
const x = await julia.call('solve', [10n, 4n], { array: Float64Array, length: 100 });
```

`julia.latest(name, result)` gives a function for input that changes continuously (a
slider): while a call is running it keeps only the newest request.

## Example: an LP solver in the browser

[Open the Tulip energy dashboard](https://simondanisch.github.io/Whisk.jl/hems/).

[examples/hems](examples/hems) optimizes a week of home energy use with
[Tulip.jl](https://github.com/ds4dm/Tulip.jl), unmodified, on every slider move.
`examples/hems/page.jl` builds the page as one HTML file.

| | native Julia 1.12 | wasm (node 26) |
|---|---|---|
| solve, median of 30 | 22 ms | 25 ms |
| start | | 28 ms |
| module size | | 9.7 MB (1.4 MB gzip) |
| build | | about 30 s |

## Example: the Lorenz attractor

The [source](examples/wasm-benchmark/recorded-graph) uses the same Bonito widgets
and Julia solver in both the [trimmed Whisk build](https://simondanisch.github.io/Whisk.jl/lorenz-trimmed/)
and the [WasmCodegen build](https://simondanisch.github.io/Whisk.jl/lorenz-wasmcodegen/).
Change the parameters to update all three WGLMakie plots, or rotate the orbit with the view-angle slider.

## Status

Whisk builds modules with Julia 1.12.7, 1.13.4 and 1.13.5 on Linux x86-64. The tests run there with 1.12.7 and 1.13.5.

- **Julia releases.** A system image only runs on the runtime of the Julia release that
  wrote it, so there is one prebuilt runtime per release: for 1.12.7, 1.13.4 and 1.13.5.
- **Portable Bonito exports.** The portable exporter compiles the package images
  inside a Linux WebAssembly runtime, using the bootstrap for Julia 1.12.7. Host
  support for the BonitoBook example is tracked by the
  [portability workflow](.github/workflows/bonitobook-portability.yml).

Not available in a module yet:

- new code in a trimmed image: there it is an error (an untrimmed one interprets it,
  or compiles it with `compiler = true`)
- CHOLMOD, libcurl, and C++ libraries that need more of libc++ than its headers
- sockets, child processes, more than one thread; pipes exist between tasks of the
  program (`Pipe()`, `redirect_stdout`)
- `llvmcall` in interpreted code
- engines without JavaScript Promise Integration (Safari) can only make plain calls

A module needs a WebAssembly engine with memory64, exception handling and SIMD.
The tests run on the Node of Electron 38 (V8 14).

## Tests

```julia
Pkg.test("Whisk")
```

Each test compiles a program, runs it under Electron's Node (`Whisk.node()`) and
compares the results with the same code run natively.

A page is checked in a browser engine, as a reader finds it: that Julia starts, that
figures are drawn, that it answers its widgets, and for the notebook that it runs new
code. The demo site is only published when both of its pages pass
([pages.yml](.github/workflows/pages.yml)):

```sh
electron --ozone-platform=x11 test/app-page.cjs <directory or URL of an exported app>
electron --ozone-platform=x11 examples/bonitobook/check.cjs <directory or URL of the notebook's page>
```

`electron` is Electron 38, the one that comes with Whisk (`Whisk.Electron_jll.electron_path`)
or from its [release archive](https://github.com/electron/electron/releases). The window
is never shown; a machine without a display runs it under `xvfb-run`.

A page can be opened in Firefox the same way, without a window and with a profile of its
own: whether Julia starts and answers there, and in the notebook compiles and runs what
is typed into a cell. Firefox is not supported yet, so this does not decide whether the
site is published; the workflow reports its result.

```sh
node test/firefox.mjs <directory or URL of a page>
```

## The runtime

`substrate/` holds what is needed to build the wasm runtime for a Julia release: the
scripts, a small patch to Julia's sources and the platform layer. Using Whisk does not
need any of it: the runtime is downloaded prebuilt (`Artifacts.toml`), and
[substrate/THIRD_PARTY.md](substrate/THIRD_PARTY.md) lists what it contains. Building
it takes Linux and the toolchain that comes as Julia packages (`Clang_jll`, `LLVM_jll`):

```sh
cd substrate
export JULIA_RELEASE=1.13.4 # the release to build for; without it, the one in JULIA_VERSION
julia --project=<env with Clang_jll and LLVM_jll> toolchain.jl   # locate the toolchain
./build-wasi-libc64.sh      # libc
./build-compiler-rt.sh      # compiler support routines
./fetch-julia-src.sh        # Julia's C sources of that release
./build-deps.sh             # PCRE2, utf8proc, SuiteSparse orderings, BLIS, FreeType, GMP, MPFR, EarCut, LAPACK bitcode
julia --project=.. unify-lapack.jl   # LAPACK: consistent call types, then liblapack.a
./build64.sh                # the runtime, into dist/<release>/
```

`toolchain.jl` and `unify-lapack.jl` run with the Julia of that release, whose LLVM
compiles the runtime: Clang_jll and LLVM_jll have to be of that LLVM version. What is
built for a release is in `substrate/work/<release>`; `releases/<minor>.env` names the
library versions, and `patches/julia-<minor>.patch` is the patch to Julia's sources.

A runtime built this way in a checkout (`substrate/dist/<release>`) is used in place
of the prebuilt one. `substrate/package.jl` packs it as the archive that
`Artifacts.toml` names.

The compiler of a module that compiles at run time is built on top of that, and is an
artifact of its own (`compiler-<release>`, `package_compiler`):

```sh
./build-llvm.sh             # LLVM, libc++ and Julia's code generator for wasm64, into dist/<release>/compiler/
```

It builds Julia's fork of LLVM (the release's own version, with the WebAssembly backend
only), a complete libc++, and Julia's code generator against them, about eight minutes
in all. [substrate/compiler](substrate/compiler) is what takes the place of a linker
there: LLVM writes an object, and that is made a wasm module which the page's loader
instantiates.

### Release archives

[Whisk CI](.github/workflows/ci.yml) builds and tests the runtime and compiler for
Julia 1.12.7 and 1.13.5. It caches the build outputs by source and toolchain.
To prepare release assets, run the workflow with an unused `artifact_build` number.
Each matrix job uploads the runtime and compiler archives plus an `Artifacts.toml`
fragment with the exact tree hashes and download checksums. The Julia 1.12.7 job
also builds the portable bootstrap and runs an expression in it before packaging.

Upload each archive at the tag named in its download URL, then merge the generated
entries into Whisk's `Artifacts.toml`. From a checkout with the runtime and compiler
built, the same packaging step can run locally.

```sh
julia --project=. substrate/package-release.jl release 11
```

## License

Whisk is under the [MIT license](LICENSE). The runtime that is linked into a module
contains other projects under their own licenses, GMP and MPFR (LGPL) among them: see
[substrate/THIRD_PARTY.md](substrate/THIRD_PARTY.md).
