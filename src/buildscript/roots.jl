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

# The trace prints a character in a type as `Char(<its bits>)`, but `Char` takes a code point.
readable(statement::AbstractString) = replace(statement, r"\b(?:Core\.)?Char\((0x[0-9a-f]{8})\)" => s"Core.bitcast(Core.Char, \1)")

"""
The signatures in the `precompile(Tuple{...})` statements of `text`, and the statements
whose signature could not be turned back into a type.

The trace prints types, and not every printed type evaluates back to the type: it may
name something that cannot be reached by name. Those statements are returned, not dropped
silently: the caller reports them.
"""
function traced_signatures(text::AbstractString)
    lookup = lookup_module()
    signatures = Any[]
    unnamed = String[]
    for line in (found.match for found in eachmatch(r"^precompile\(Tuple\{.*?\}\)$"ms, text))
        statement = Meta.parse(readable(line); raise = false)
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
    rejected = Any[]
    for signature in signatures
        Base.Compiler.add_entrypoint(signature) || push!(rejected, signature)
    end
    println(stderr, "[whisk] warm-up: ", length(signatures), " dynamically dispatched methods recorded and made entry points")
    left_out = joinpath(dirname(roots), "dispatch-left-out.txt")
    open(left_out, "w") do io
        foreach(line -> println(io, "not readable: ", line), unnamed)
        foreach(signature -> println(io, "not an entry point: ", signature), rejected)
    end
    isempty(unnamed) && isempty(rejected) ||
        println(stderr, "[whisk] ", length(unnamed) + length(rejected), " recorded signatures were left out, most often code of the warm-up itself; they are listed in ", left_out)
    return length(signatures)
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
