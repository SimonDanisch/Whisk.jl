"""
    Whisk

Compile Julia programs to WebAssembly modules that run Julia's own runtime.

The pipeline has three steps, each leaning on stock Julia as far as it goes:

1. **Image** (`emit_image`): the installed `julia` binary compiles the program ahead of
   time exactly as `juliac` does (`--trim`, juliac's build script), but writes
   unoptimized LLVM bitcode (`--output-unopt-bc`) instead of a native object. The
   result is Julia's regular system-image layout: code shards, the image tables and
   the serialized heap.
2. **Retarget** (`retarget`): each bitcode module is given the wasm64 target, run
   through Julia's own optimization and GC-lowering passes, and compiled to a wasm
   object. Whisk adds only what differs on wasm: how the current task is found, typed
   indirect calls, `setjmp`, and binding `ccall`s at link time.
3. **Link** (`link`): the objects are linked with the prebuilt wasm runtime (Julia's C
   runtime compiled for wasm64, see `substrate/`) by the `lld` that ships with Julia.

`Whisk.build` runs all three.
"""
module Whisk

using LLVM, LLVM.IR, LLVM.Build, LLVM.Passes
using LLVM.Interop
using LLD_jll
import Electron_jll
import JSON
import Pkg
using Artifacts, LazyArtifacts
import Tar
import TOML

# The WebAssembly backend is part of Julia's bundled LLVM but, unlike the host
# backend, is not initialized by default.
function __init__()
    LLVM.InitializeWebAssemblyTarget()
    LLVM.InitializeWebAssemblyTargetInfo()
    LLVM.InitializeWebAssemblyTargetMC()
    LLVM.InitializeWebAssemblyAsmPrinter()
    LLVM.InitializeWebAssemblyAsmParser()
    # Implement setjmp/longjmp (Julia's exceptions) with wasm exception handling. This
    # is an option of the WebAssembly backend only; the host JIT is not affected.
    LLVM.clopts("-wasm-enable-sjlj")
end

include("archive.jl")
include("wasmobject.jl")
include("runtime.jl")
include("image.jl")
include("passes.jl")
include("float16.jl")
include("ccall.jl")
include("retarget.jl")
include("unify.jl")
include("symboltable.jl")
include("packages.jl")
include("link.jl")
include("files.jl")
include("build.jl")
include("hosting.jl")
include("wasm_precompile.jl")
include("recorded_runtime.jl")
include("site.jl")

export build, publish, WASMSession

end # module Whisk
