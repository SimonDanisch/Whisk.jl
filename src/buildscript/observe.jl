# Observing which methods a program reaches by dynamic dispatch.
#
# Run as the program of an ordinary Julia process by `Whisk.observe_dispatch`:
#
#     julia --trace-dispatch=<trace> observe.jl <user file> <warm-up file> <trace> <output> <patches>...
#
# The process loads the user's file, applies the method patches the image is built
# with (juliac's adaptations of Base for trimming: they change which methods a call
# reaches), runs the code in the warm-up file, and writes one `precompile(Tuple{...})`
# statement per dynamically dispatched method to <output>.
# It is separate from the compiling process so that nothing the warm-up leaves behind
# (filled caches, lazily initialized handles, advanced random state) ends up in the
# image, and because a process that writes an image does not initialize the libraries
# of the system image (BLAS among them) and cannot run arbitrary code.
#
# Julia's dispatch trace (`--trace-dispatch`) writes a statement the first time a method
# instance is selected by a dynamic call. Two things stand between it and "what the
# program dispatches to":
#
# * Type inference and the JIT dispatch dynamically all the time while they compile the
#   program. So the warm-up runs twice, and only the second, fully compiled run counts.
# * A call that hits the dispatch cache is not traced, and the stock system image ships
#   with that cache filled (about 26,000 entries: `+(::Float64, ::Float64)` and the
#   like). Before the second run every cache entry is therefore invalidated, which is
#   what redefining a method does to the entries it affects, and every method instance
#   is marked as not yet recorded.
#
# This reads internal runtime structures (Core.MethodCache, Core.TypeMapEntry, the flags
# of Core.MethodInstance). Layout: Julia 1.12.

module WhiskObserver

"`JL_MI_FLAGS_MASK_DISPATCHED` (julia.h): the trace has recorded this method instance."
const MI_DISPATCHED = 0x02

function expire!(entry::Core.TypeMapEntry)
    @atomic entry.max_world = UInt(0)
    expire!(@atomic entry.next)
end
expire!(level::Core.TypeMapLevel) =
    foreach(expire!, (level.arg1, level.targ, level.name1, level.tname, level.list, level.any))
function expire!(table::Memory{Any})
    for index in eachindex(table)
        isassigned(table, index) && expire!(table[index])
    end
end
expire!(@nospecialize(other)) = nothing      # table keys (types) and empty slots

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

"""
    expire_dispatch_caches!()

Invalidate every entry of the method-dispatch cache and let the dispatch trace record
method instances it has already recorded once again.
"""
function expire_dispatch_caches!()
    cache = Core.methodtable.cache
    expire!(@atomic cache.leafcache)
    expire!(@atomic cache.cache)
    Base.visit(Core.methodtable) do method
        foreach(instance -> dispatched!(instance, false), Base.specializations(method))
    end
    return nothing
end

function main(userfile::String, warmupfile::String, trace::String, output::String, patches::String...)
    Base.include(Main, userfile)
    foreach(patch -> Base.include(Main, patch), patches)
    # The warm-up as one function, called through `Core.eval` so that nothing but the
    # call itself happens in the latest world; in particular no parsing and loading
    # machinery runs inside the observed stretch.
    workload = Base.include_string(Main, "() -> begin\n$(read(warmupfile, String))\nend", warmupfile)
    run = Expr(:call, workload)
    Core.eval(Main, run)
    expire_dispatch_caches!()
    # the call of the warm-up function is not one of the program's
    dispatched!(Base.method_instance(workload, Tuple{}), true)
    start = filesize(trace)
    Core.eval(Main, run)
    stop = filesize(trace)
    write(output, @view read(trace)[start+1:stop])
    return nothing
end

end # module WhiskObserver

WhiskObserver.main(ARGS...)
