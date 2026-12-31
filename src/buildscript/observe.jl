# Observing which methods a program reaches by dynamic dispatch.
#
# Run as the program of an ordinary Julia process by `Whisk.observe_dispatch`:
#
#     julia observe.jl <user file> <warm-up file> <patches>...
#
# The process loads the user's file, applies the method patches the image is built
# with (juliac's adaptations of Base for trimming: they change which methods a call
# reaches), runs the code in the warm-up file, and writes one `precompile(Tuple{...})`
# statement per dynamically dispatched method to its standard error.
# It is separate from the compiling process so that nothing the warm-up leaves behind
# (filled caches, lazily initialized handles, advanced random state) ends up in the
# image, and because a process that writes an image does not initialize the libraries
# of the system image (BLAS among them) and cannot run arbitrary code.
#
# Julia's dispatch trace writes a statement the first time a method instance is selected
# by a dynamic call that misses the dispatch cache. Three things stand between it and
# "what the program dispatches to":
#
# * Type inference and the JIT dispatch dynamically all the time while they compile the
#   program. So the warm-up runs twice, and the trace is switched on (the runtime's
#   `jl_force_trace_dispatch_enable`, which is what `@trace_dispatch` uses) for the
#   second, fully compiled run only.
# * A call that hits the dispatch cache is not traced, and the stock system image ships
#   with that cache filled (about 26,000 entries: `+(::Float64, ::Float64)` and the
#   like). Before the second run every cache entry is therefore invalidated, which is
#   what redefining a method does to the entries it affects.
# * A method instance is traced once, and the system image ships with that mark set on
#   everything its own build dispatched to. The marks are cleared.
#
# Whatever dispatches dynamically between the invalidation and the second run puts its
# entry back into the cache, and the program's own call of that method would then go
# unseen. So the marks are cleared first, and the invalidation, which comes last, is
# written to make no dynamic call itself.
#
# This reads internal runtime structures (Core.MethodCache, Core.TypeMapEntry, the flags
# of Core.MethodInstance). Layout: Julia 1.12.

module WhiskObserver

"`JL_MI_FLAGS_MASK_DISPATCHED` (julia.h): the trace has recorded this method instance."
const MI_DISPATCHED = 0x02

"""
    expire!(node) -> count

Invalidate every entry of the dispatch cache below `node` and return how many were
still valid. `node` is a cache entry (the head of a list), a level of the cache's
tree, one of a level's hash tables, or anything else found in a table slot (keys,
`nothing`).

One method that tells the cases apart itself: dispatching on them would be dynamic.
"""
function expire!(@nospecialize(node))
    count = 0
    if node isa Core.TypeMapEntry
        entry = node
        while true
            count += (@atomic entry.max_world) != 0
            @atomic entry.max_world = UInt(0)
            next = @atomic entry.next
            next isa Core.TypeMapEntry || break
            entry = next
        end
    elseif node isa Core.TypeMapLevel
        count += expire!(node.arg1) + expire!(node.targ) + expire!(node.name1) + expire!(node.tname) +
                 expire!(node.list) + expire!(node.any)
    elseif node isa Memory{Any}
        for index in 1:length(node)
            isassigned(node, index) && (count += expire!(@inbounds node[index]))
        end
    end
    return count::Int
end

"""
    dispatched!(instance, recorded)

Set or clear the "already recorded" bit of a method instance. The `flags` field is
declared `Bool` but holds a bit mask (julia.h), so it is accessed as the byte it is.
"""
function dispatched!(instance::Core.MethodInstance, recorded::Bool)
    offset = fieldoffset(Core.MethodInstance, Base.fieldindex(Core.MethodInstance, :flags))
    GC.@preserve instance begin
        flags = Ptr{UInt8}(pointer_from_objref(instance)) + offset
        unsafe_store!(flags, recorded ? unsafe_load(flags) | MI_DISPATCHED : unsafe_load(flags) & ~MI_DISPATCHED)
    end
    return nothing
end

"Let the dispatch trace record every method instance (again)."
function clear_dispatched!()
    Base.visit(Core.methodtable) do method
        foreach(instance -> dispatched!(instance, false), Base.specializations(method))
    end
    return nothing
end

"Invalidate every entry of the method-dispatch cache and return how many were valid."
function expire_dispatch_cache!()
    cache = Core.methodtable.cache
    return expire!(@atomic cache.leafcache) + expire!(@atomic cache.cache)
end

"""
    unobserved(f)

Call `f` from a warm-up without tracing what it dispatches to: for work that belongs to
the build and not to the program. What `f` leaves in the dispatch cache would hide the
program's own calls of the same methods, so the cache is emptied again afterwards.
"""
function unobserved(f)
    @ccall jl_force_trace_dispatch_disable()::Cvoid
    try
        return f()
    finally
        clear_dispatched!()
        expire_dispatch_cache!()
        @ccall jl_force_trace_dispatch_enable()::Cvoid
    end
end

"""
Make `Base.invokelatest` a direct call, as it is in a trimmed image: the calls a program
makes through it are then dispatched, and observed, as they will be in the image.

juliac's patches did this themselves up to JuliaC 0.3.12, and still do in the scripts Julia
1.12 ships. Since JuliaC 0.3.13 its build script does it instead, as its last step.
"""
function call_latest_directly!()
    isdefined(Base, :invokelatest_trimmed) && return nothing
    @eval Base begin
        invokelatest_trimmed(f, args...; kwargs...) = f(args...; kwargs...)
        const invokelatest = invokelatest_trimmed
    end
    return nothing
end

function main(userfile::String, warmupfile::String, patches::String...)
    isempty(patches) || Base.include(Main, joinpath(@__DIR__, "limits.jl"))
    Base.include(Main, userfile)
    foreach(patch -> Base.include(Main, patch), patches)
    # patches mean a trimmed image
    isempty(patches) || call_latest_directly!()
    # The warm-up as one function, called through `Core.eval` so that nothing but the
    # call itself happens in the latest world; in particular no parsing and loading
    # machinery runs inside the observed stretch.
    workload = Base.include_string(Main, "() -> begin\n$(read(warmupfile, String))\nend", warmupfile)
    run = Expr(:call, workload)
    # What a program does only once (filling a cache, loading a file) happens in this first
    # run, so it is traced as well. The compiler works during it; `observe_dispatch` drops
    # what is recognizably the compiler's.
    clear_dispatched!()
    expire_dispatch_cache!()
    @ccall jl_force_trace_dispatch_enable()::Cvoid
    Core.eval(Main, run)
    @ccall jl_force_trace_dispatch_disable()::Cvoid
    # once to compile these functions, which fills the cache again
    clear_dispatched!()
    expire_dispatch_cache!()
    clear_dispatched!()
    # the call of the warm-up function is not one of the program's
    dispatched!(Base.method_instance(workload, Tuple{}), true)
    expire_dispatch_cache!()
    # the invalidation must have left nothing behind (see the top of the file)
    recreated = expire_dispatch_cache!()
    @ccall jl_force_trace_dispatch_enable()::Cvoid
    Core.eval(Main, run)
    @ccall jl_force_trace_dispatch_disable()::Cvoid
    recreated == 0 || @warn "The dispatch cache was not empty when the warm-up ran; calls of $recreated methods may be missing from the observation."
    return nothing
end

end # module WhiskObserver

WhiskObserver.main(ARGS...)
