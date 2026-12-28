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
    LLVM.TargetMachine(LLVM.Target(; triple = target.triple), target.triple; features = target.features)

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
    layout = string(LLVM.DataLayout(tm))
    layout = replace(layout, r"-p(10|20):\d+:\d+" => "", r"-ni:[\d:]+" => "")
    return layout * "-ni:10:11:12:13"
end

"""
Julia's intrinsic lowering (`buildIntrinsicLoweringPipeline` in its pipeline.cpp, at
optimization level 2 and above) as two pipelines: what runs before `LowerPTLS` and what
runs after it. The passes are those of the running Julia, and so is their order: up to
Julia 1.12 a pass lowers the exception handlers, which the code generator does itself
from 1.13 on.

One pass differs: where Julia takes the pointers of its own address spaces back to the
plain one (`RemoveJuliaAddrspaces`), every address space is taken back
(`RemoveAddrspaces`). Code for GPUs keeps pointers in address spaces of its own
(`Core.LLVMPtr{T,1}`), which are all the same memory to a CPU; a wasm module has the
one address space, and its backend cannot select a cast between two.
"""
const INTRINSIC_LOWERING = VERSION < v"1.13-" ?
    ("function(LowerExcHandlers),RemoveNI,function(LateLowerGCFrame,FinalLowerGC,dse,gvn,sccp,dce)",
     "RemoveAddrspaces,function(instcombine<no-verify-fixpoint>,simplifycfg)") :
    ("RemoveNI,function(LateLowerGCFrame,FinalLowerGC,ExpandAtomicModify)",
     "RemoveAddrspaces,function(dse,gvn,sccp,dce,instcombine<no-verify-fixpoint>,simplifycfg)")

"""
Whether `Float16` computations are rewritten before the backend sees them (float16.jl):
from LLVM 19 on, whose backend freezes values on its own. For LLVM 18 the freezes that
are written in the IR are all there is to take care of (`freeze_float16!`).
"""
const SOFTEN_FLOAT16 = Base.libllvm_version >= v"19"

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
        return convert(Vector{UInt8}, LLVM.emit(tm, mod, LLVM.API.LLVMObjectFile))
    end
end

"The IR half of [`retarget`](@ref): turn Julia's host bitcode `mod` into IR for `tm`."
function retarget!(mod::LLVM.Module, tm::LLVM.TargetMachine, bindings::CcallBindings, runtime::Runtime,
                   target::WasmTarget; optlevel::Integer = 3, image::ImageSymbols = ImageSymbols())
    mod.triple = target.triple
    mod.datalayout = julia_datalayout(tm)
    image.loader_symbols || realign_image_data!(mod)
    relocate_thread_state!(mod)
    strip_host_attributes!(mod)
    refuse_trampolines!(mod)
    retarget_multiversioning!(mod, target)
    drop_host_cpu_hints!(mod)
    declare_runtime_functions!(mod, runtime)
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
    before_ptls, after_ptls = INTRINSIC_LOWERING
    # what the GC lowering roots has to be a pointer or null
    define_tracked_pointers!(mod)
    run_passes!(mod, tm, before_ptls)
    relocate_pools!(mod)
    lower_ptls!(mod)
    run_passes!(mod, tm, after_ptls)

    # Float16: before the vectorizer, which then finds no arithmetic on them to put
    # into vectors, and again for what the passes after it have made of the rest
    SOFTEN_FLOAT16 && soften_float16!(mod)
    # all pointers are plain now: vectorize for wasm SIMD, then Julia's cleanup stage
    run_passes!(mod, tm, "function(loop-vectorize,slp-vectorizer,instcombine<no-verify-fixpoint>," *
        "div-rem-pairs,DemoteFloat16,gvn,simplifycfg,adce)")
    SOFTEN_FLOAT16 ? soften_float16!(mod) : freeze_float16!(mod)
    untail_struct_calls!(mod)
    lower_setjmp!(mod)
    widen_invoke_wrappers!(mod)
    privatize_image_symbols!(mod, image)
    verify(mod)
    return mod
end

"""
Julia's `JL_CACHE_BYTE_ALIGNMENT` (julia_atomics.h) in the wasm runtime and in the Julia
that compiles. It is part of the layout of system images and of the thread state.
"""
const RUNTIME_CACHE_ALIGNMENT = 64
const HOST_CACHE_ALIGNMENT = Sys.isapple() && Sys.ARCH === :aarch64 ? 128 : 64

"""
    realign_image(bytes, from, to) -> Vector{UInt8}

The system image `bytes` with its constant data aligned to `to` in place of `from`.

An image starts with the size of its objects and the objects, then comes the size of
the constant data and, after padding, that data. The reader computes the padding with
the alignment it was compiled with, so it has to be the runtime's. What follows is
moved by a multiple of 8 bytes, which its own alignment allows. The length stays.
"""
function realign_image(bytes::Vector{UInt8}, from::Integer, to::Integer)
    from >= to || throw(ArgumentError("cannot align an image to more than it was written with"))
    word = sizeof(UInt64)
    objects_size = Int(only(reinterpret(UInt64, bytes[1:word])))
    sizes_end = word + objects_size + word
    surplus = cld(sizes_end, from) * from - cld(sizes_end, to) * to
    return [bytes[1:sizes_end]; bytes[sizes_end+surplus+1:end]; zeros(UInt8, surplus)]
end

"""
    relocate_pools!(mod)

Give allocations the runtime's offsets of the GC's memory pools.

Julia's GC lowering passes `jl_gc_small_alloc` the offset of a pool in the thread state
of the host (`jl_gc_classify_pools`). The pools are in its first member with cache line
alignment (`gc_tls` in julia_threads.h), and what precedes that fits into one line.
"""
function relocate_pools!(mod::LLVM.Module)
    surplus = HOST_CACHE_ALIGNMENT - RUNTIME_CACHE_ALIGNMENT
    surplus == 0 && return mod
    for name in ("ijl_gc_small_alloc", "jl_gc_small_alloc")
        haskey(LLVM.functions(mod), name) || continue
        for use in collect(LLVM.uses(LLVM.functions(mod)[name]))
            call = LLVM.user(use)
            offset = LLVM.operands(call)[2]::LLVM.ConstantInt
            LLVM.operands(call)[2] = ConstantInt(LLVM.value_type(offset), convert(Int, offset) - surplus)
        end
    end
    return mod
end

"""
    gc_state_end(alignment) -> bytes

The offset in Julia's thread state of what follows the GC's part (`gc_tls` in
julia_threads.h), which holds two cache line aligned queues (gc-tls-stock.h).
The same for Julia 1.12 and 1.13.
"""
function gc_state_end(alignment::Integer)
    aligned(size) = cld(size, alignment) * alignment
    pools_and_pages = 1504
    queues = aligned(6 * alignment + 256)
    counters_and_sweep_list = 288
    return alignment + aligned(aligned(pools_and_pages) + queues + counters_and_sweep_list)
end

"""
    relocate_thread_state!(mod)

Give code that accesses the thread state directly the runtime's offsets.

Julia's code generator writes some runtime calls out as such accesses (`jl_set_next_task`
and `jl_sigatomic_begin` in ccall.cpp), with the offsets of the host. Those of the
fields before the GC's part are the same everywhere.
"""
function relocate_thread_state!(mod::LLVM.Module)
    host_end = gc_state_end(HOST_CACHE_ALIGNMENT)
    surplus = host_end - gc_state_end(RUNTIME_CACHE_ALIGNMENT)
    surplus == 0 && return mod
    for f in mod.functions, block in f.blocks, instruction in block.instructions
        is_thread_state_field(instruction) || continue
        index = LLVM.operands(instruction)[2]
        unit = gep_unit(instruction)
        convert(Int, index) * unit >= host_end || continue
        LLVM.operands(instruction)[2] = ConstantInt(LLVM.value_type(index), convert(Int, index) - surplus ÷ unit)
    end
    return mod
end

has_constant_index(value) = value isa LLVM.GetElementPtrInst && length(LLVM.operands(value)) == 2 &&
    LLVM.operands(value)[2] isa LLVM.ConstantInt

function gep_unit(gep::LLVM.GetElementPtrInst)
    element = LLVM.LLVMType(LLVM.API.LLVMGetGEPSourceElementType(gep))
    return element isa LLVM.PointerType ? sizeof(Ptr) : element isa LLVM.IntegerType ? LLVM.width(element) ÷ 8 :
        error("unexpected element type $element in an access to the thread state")
end

"Whether `value` is the address of a field of the thread state, which code loads from the current task."
function is_thread_state_field(value)
    has_constant_index(value) || return false
    state = first(LLVM.operands(value))
    state isa LLVM.LoadInst || return false
    location = first(LLVM.operands(state))
    has_constant_index(location) || return false
    task = first(LLVM.operands(location))
    return has_constant_index(task) &&
        convert(Int, LLVM.operands(location)[2]) == unsafe_load(cglobal(:jl_task_ptls_offset, Cint)) &&
        convert(Int, LLVM.operands(task)[2]) == -unsafe_load(cglobal(:jl_task_gcstack_offset, Cint))
end

"Give the system image in `mod`, if it is the module that holds it, the layout the runtime reads."
function realign_image_data!(mod::LLVM.Module; from::Integer = HOST_CACHE_ALIGNMENT, to::Integer = RUNTIME_CACHE_ALIGNMENT)
    from == to && return mod
    haskey(LLVM.globals(mod), "jl_system_image_data") || return mod
    variable = LLVM.globals(mod)["jl_system_image_data"]
    data = LLVM.initializer(variable)
    data === nothing && return mod
    len = Ref{Csize_t}()
    bytes = copy(unsafe_wrap(Array, Ptr{UInt8}(LLVM.API.LLVMGetAsString(data, len)), len[]))
    LLVM.initializer!(variable, ConstantDataArray(LLVM.Int8Type(), realign_image(bytes, from, to)))
    return mod
end

function run_passes!(mod::LLVM.Module, tm::LLVM.TargetMachine, pipeline::String)
    @dispose builder = PassBuilder() begin
        add!(builder, pipeline)
        run!(builder, mod, tm)
    end
    return mod
end

"""
    available_memory() -> bytes

The memory the machine can still hand out without swapping: `MemAvailable` on Linux,
elsewhere what Julia reports as free.
"""
function available_memory()
    meminfo = "/proc/meminfo"
    if isfile(meminfo)
        for line in eachline(meminfo)
            startswith(line, "MemAvailable:") && return parse(Int, split(line)[2]) * 1024
        end
    end
    return Int(Sys.free_memory())
end

"""
    side_by_side(f, items; jobs, memory = 3 * 2^30) -> Vector

`f(item)` for every item, at most `jobs` of them at the same time; the results in the
order of the items.

Compiling one module of an image takes more than a gigabyte for minutes. A machine
that runs out of memory kills whatever is largest, which is usually not the build. So
a further item is only started while `memory` bytes are available; one always runs.
"""
function side_by_side(f, items; jobs::Integer, memory::Integer = 3 * 2^30)
    slots = Base.Semaphore(jobs)
    start = ReentrantLock()
    running = Threads.Atomic{Int}(0)
    tasks = map(items) do item
        Threads.@spawn Base.acquire(slots) do
            lock(start) do
                while running[] > 0 && available_memory() < memory
                    sleep(1)
                end
                Threads.atomic_add!(running, 1)
            end
            try
                f(item)
            finally
                Threads.atomic_sub!(running, 1)
            end
        end
    end
    return map(fetch, tasks)
end
