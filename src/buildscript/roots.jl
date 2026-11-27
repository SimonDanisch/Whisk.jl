# Trimming keeps what is reachable from the entry points by calls the compiler can
# resolve. A call it cannot resolve (through an untyped container, `invokelatest`, a
# callback stored as `Any`) leaves no trace in the image, and fails at run time.
# Julia's answer for ahead-of-time compilation is to run the program and record what
# it dispatched to dynamically (observe.jl, in a process of its own). Here every
# recorded signature becomes an entry point of the image.

module WhiskRoots

"""
A module in which the types of a recorded signature can be looked up. The trace names
them from their top-level module down (`LDLFactorizations.ldl_analyze`), which is a
loaded package, whether or not the program imported it, or a module defined in `Main`.
"""
function lookup_module()
    lookup = Module(:WhiskLookup)
    modules = Dict{Symbol,Module}(nameof(mod) => mod for mod in Base.loaded_modules_array())
    for name in names(Main; all = true)
        isdefined(Main, name) || continue
        value = getglobal(Main, name)
        value isa Module && (modules[name] = value)
    end
    for (name, mod) in modules
        Core.eval(lookup, :(const $name = $mod))
    end
    return lookup
end

"""
The signatures in the `precompile(Tuple{...})` statements of `text`, and the statements
whose signature could not be turned back into a type.

The trace prints types, and not every printed type evaluates back to the type: it may
name something that cannot be reached by name, or have a value parameter whose printed
form is not valid (an invalid `Char`). Those statements are returned, not dropped
silently: the caller reports them.
"""
function traced_signatures(text::AbstractString)
    lookup = lookup_module()
    signatures = Any[]
    unnamed = String[]
    for line in eachline(IOBuffer(text))
        statement = Meta.parse(line; raise = false)
        Meta.isexpr(statement, :call, 2) && statement.args[1] === :precompile || continue
        signature = try
            Core.eval(lookup, statement.args[2])
        catch err
            err isa Exception || rethrow()
            push!(unnamed, line)
            continue
        end
        signature isa DataType && signature <: Tuple && !Base.has_free_typevars(signature) &&
            push!(signatures, signature)
    end
    return signatures, unnamed
end

"Make every method recorded in the file `roots` an entry point of the image."
function add_entrypoints(roots::String)
    signatures, unnamed = traced_signatures(read(roots, String))
    added = 0
    for signature in signatures
        # what Base.Experimental.entrypoint does, for a signature instead of (f, types)
        added += ccall(:jl_add_entrypoint, Int32, (Any,), signature)
    end
    println(stderr, "[whisk] warm-up: ", length(signatures), " dynamically dispatched methods recorded, ",
            added, " added as entry points")
    if !isempty(unnamed)
        println(stderr, "[whisk] ", length(unnamed), " recorded signatures could not be read back and were not added:")
        for line in unnamed
            println(stderr, "    ", line)
        end
    end
    return added
end

"""
Have every method recorded in the file `roots` compiled into the image: the
equivalent, for an image that is not trimmed, of running the `precompile` statements.
"""
function add_precompiles(roots::String)
    signatures, unnamed = traced_signatures(read(roots, String))
    compiled = count(precompile, signatures)
    println(stderr, "[whisk] warm-up: ", length(signatures), " compiled methods recorded, ", compiled,
            " will be compiled into the image; ", length(unnamed), " signatures could not be read back")
    return compiled
end

end # module WhiskRoots
