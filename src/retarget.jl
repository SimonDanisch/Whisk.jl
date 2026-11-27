# Step 2: compile Julia's bitcode modules for wasm.

"""
    WasmTarget(; triple, features)

The WebAssembly target Whisk compiles for. `wasm64` because Julia's system image is a
dump of 64-bit data structures laid out by the 64-bit host; the runtime in
`substrate/` is built with the same feature set.
"""
Base.@kwdef struct WasmTarget
    triple::String = "wasm64-unknown-unknown"
    features::String = "+tail-call,+sign-ext,+bulk-memory,+mutable-globals,+nontrapping-fptoint,+simd128,+exception-handling"
end

machine(target::WasmTarget) =
    LLVM.TargetMachine(LLVM.Target(; triple = target.triple), target.triple, "", target.features)

"""
    julia_datalayout(tm) -> String

The data layout to optimize Julia IR under: the wasm layout with Julia's GC address
spaces (10–13) declared non-integral, full-width pointers.

LLVM's wasm layout gives address spaces 10 and 20 a special meaning (opaque 8-bit
`externref`/`funcref` values). Julia uses 10–13 for GC-tracked pointers, which must be
ordinary 64-bit pointers while Julia's passes run. After those passes all pointers are
in address space 0 and the backend's own layout applies again.
"""
function julia_datalayout(tm::LLVM.TargetMachine)
    layout = string(DataLayout(tm))
    layout = replace(layout, r"-p(10|20):\d+:\d+" => "", r"-ni:[\d:]+" => "")
    return layout * "-ni:10:11:12:13"
end

"""
    retarget(bitcode, bindings, runtime, target = WasmTarget(); optlevel = 3, image = ImageSymbols()) -> Vector{UInt8}

Compile one module of a Julia image (as emitted by `emit_image`, or by precompiling a
package) to a wasm object. `bindings` are the image's `ccall` bindings
([`CcallBindings`](@ref)), `image` the names of its symbols ([`ImageSymbols`](@ref)).

The module goes through Julia's own pipeline with the wasm target machine, so the
optimizations, GC frame lowering and image tables are exactly Julia's; see the
comments on the individual stages.
"""
function retarget(bitcode::Vector{UInt8}, bindings::CcallBindings, runtime::Runtime,
                  target::WasmTarget = WasmTarget(); optlevel::Integer = 3, image::ImageSymbols = ImageSymbols())
    @dispose ctx = Context() begin
        tm = machine(target)
        mod = parse(LLVM.Module, bitcode)
        retarget!(mod, tm, bindings, runtime, target; optlevel, image)
        return convert(Vector{UInt8}, emit(tm, mod, LLVM.API.LLVMObjectFile))
    end
end

"The IR half of [`retarget`](@ref): turn Julia's host bitcode `mod` into IR for `tm`."
function retarget!(mod::LLVM.Module, tm::LLVM.TargetMachine, bindings::CcallBindings, runtime::Runtime,
                   target::WasmTarget; optlevel::Integer = 3, image::ImageSymbols = ImageSymbols())
    triple!(mod, target.triple)
    datalayout!(mod, julia_datalayout(tm))
    strip_host_attributes!(mod)
    retarget_multiversioning!(mod, target)
    drop_host_cpu_hints!(mod)
    bind_ccalls!(mod, bindings, runtime)

    # Julia's optimization pipeline (the one `julia --output-o` runs), with
    # `dump_native` so that it also builds the image's function and global tables.
    # Left out here and done below: intrinsic lowering, because its last stage has
    # no wasm case, and vectorization, because the wasm backend cannot cost vectors
    # of GC-tracked pointers.
    run_passes!(mod, tm,
        "julia<level=$optlevel;dump_native;no_lower_intrinsics;no_enable_vector_pipeline;no_cleanup>")

    # Julia's intrinsic lowering, in pipeline.cpp's order, with LowerPTLS replaced
    # by the wasm version.
    run_passes!(mod, tm, "function(LowerExcHandlers),RemoveNI," *
        "function(LateLowerGCFrame,FinalLowerGC,dse,gvn,sccp,dce)")
    lower_ptls!(mod)
    run_passes!(mod, tm, "RemoveJuliaAddrspaces," *
        "function(instcombine<no-verify-fixpoint>,simplifycfg)")

    # all pointers are plain now: vectorize for wasm SIMD, then Julia's cleanup stage
    run_passes!(mod, tm, "function(loop-vectorize,slp-vectorizer,instcombine<no-verify-fixpoint>," *
        "div-rem-pairs,DemoteFloat16,gvn,simplifycfg,adce)")

    freeze_float16!(mod)
    lower_setjmp!(mod)
    widen_invoke_wrappers!(mod)
    privatize_image_symbols!(mod, image)
    verify(mod)
    return mod
end

function run_passes!(mod::LLVM.Module, tm::LLVM.TargetMachine, pipeline::String)
    @dispose builder = NewPMPassBuilder() begin
        add!(builder, pipeline)
        run!(builder, mod, tm)
    end
    return mod
end
