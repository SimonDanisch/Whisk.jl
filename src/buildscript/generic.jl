# A warm-up reaches a method with some combinations of argument types, and the program may
# reach it with others. For a method without code for the types at hand, Julia's runtime
# looks for code that takes arguments of any type (`Method.unspecialized`) before it throws
# a `MissingCodeError`. So compile that version too, of every method the image uses.

module WhiskGeneric

using Base: Compiler
using Core: CodeInstance, MethodInstance, SimpleVector
using ..WhiskSkipped: collected
using ..WhiskForeign
using ..WhiskUnseen: inferred_code, open_calls

add_methods!(methods, seen, ::Any) = nothing
add_methods!(methods, seen, instance::MethodInstance) = (instance.def isa Method && push!(methods, instance.def); nothing)
function add_methods!(methods, seen, code::CodeInstance)
    code in seen && return
    push!(seen, code)
    add_methods!(methods, seen, Compiler.get_ci_mi(code))
    # inlined calls leave no instance of their own in the image, but the generic version makes them
    isdefined(code, :edges) && foreach(edge -> add_methods!(methods, seen, edge), code.edges::SimpleVector)
    return
end

function used_methods(infos)
    methods, seen = Set{Method}(), Set{CodeInstance}()
    foreach(info -> add_methods!(methods, seen, info), infos)
    return methods
end

has_generic_version(method::Method) = isdefined(method, :source) && !isdefined(method, :ccallable)   # `if @generated` has a source too
generic_version(method::Method) = Base.isdispatchtuple(method.sig) ? Compiler.specialize_method(method, method.sig, Core.svec()) :
                                  ccall(:jl_get_unspecialized, Any, (Any,), method)::MethodInstance

"The methods a call that `method` accepts can reach: itself and every more specific one."
reachable(method::Method) = Method[match.method for match in Base._methods_by_ftype(method.sig, -1, Base.get_world_counter())::Vector]

compiled_methods(infos) = Set{Method}(Compiler.get_ci_mi(info).def for info in infos if info isa CodeInstance)

"The `__init__` functions, which Julia makes entry points only when it writes the image."
function init_functions()
    found = MethodInstance[]
    Compiler.visit(Core.methodtable) do method
        method.name === :__init__ && Base.isdispatchtuple(method.sig) && push!(found, generic_version(method))
        return true
    end
    return found
end

"Replace the body of a method the program does not use, so that calling it only reports that it is missing."
function make_stub!(method::Method)
    source = Base.uncompressed_ir(method)
    source.code = Any[Expr(:call, GlobalRef(Core, :throw), Core.MissingCodeError(generic_version(method))), Core.ReturnNode()]
    source.ssavaluetypes = 2
    source.ssaflags = zeros(UInt32, 2)
    source.debuginfo = Core.DebugInfo(method)
    source.purity = method.purity = 0x0000       # the method may be declared not to throw
    method.source = source
    return
end

# Code for arguments of any type asks inference for the type of a result at run time, for
# example of the elements `map` collects. There is no inference in a trimmed module. `Any`
# is a valid answer: containers then get their type from the elements they are given.
Core.eval(Compiler, :(return_type(@nospecialize(f), t::DataType) = Any))
Core.eval(Compiler, :(return_type(t::DataType) = Any))
const RETURN_TYPE = [which(Compiler.return_type, Tuple{Any, DataType}), which(Compiler.return_type, Tuple{DataType})]

"The one method a call can reach whose argument types are not known, or nothing if there are several."
function only_target(signature)
    matches = Base._methods_by_ftype(signature, 1, Base.get_world_counter())
    return matches isa Vector && length(matches) == 1 ? only(matches).method : nothing
end

"""
A call the compiler cannot resolve still has a known target if the function has only one
method for it. Add these methods, also those only reached from the added ones.
"""
function add_only_targets!(generic::Set{Method})
    entrypoints, seen, added = Compiler._entrypoint_mis, Set{Any}(), 0
    while true
        signatures = Set{Any}(signature for (caller, info) in inferred_code(collected(Any[entrypoints...])) for (_, signature) in open_calls(info, caller))
        targets = Set{Method}(target for target in map(only_target, collect(setdiff!(signatures, seen))) if target !== nothing)
        union!(seen, signatures)
        new = filter!(has_generic_version, setdiff!(targets, generic))
        isempty(new) && break
        union!(generic, new); added += length(new)
        append!(entrypoints, map(generic_version, collect(new)))
    end
    Core.println(Core.stderr, "[whisk] ", added, " methods added that are the only target of a call")
    return
end

function add_entrypoints!()
    entrypoints = append!(Compiler._entrypoint_mis, init_functions())
    infos = collected(Any[entrypoints...])
    WhiskForeign.report(infos)
    used = union!(used_methods(infos), RETURN_TYPE)
    generic = filter(has_generic_version, used)
    append!(entrypoints, map(generic_version, collect(generic)))
    haskey(ENV, "WHISK_ONLY_TARGETS") && add_only_targets!(generic)
    Core.println(Core.stderr, "[whisk] ", length(generic), " of ", length(used), " methods in use compiled for arguments of any type")
    return generic
end

"""
Trimming removes methods without code. If a more specific one is gone, a call meant for it
would run the generic version of another method and give a wrong result, not an error. So
those the program does not use stay, as stubs.

This has to be the last step: the compiling process cannot use these methods itself any more.
"""
function add_stubs!(generic::Set{Method})
    entrypoints = Compiler._entrypoint_mis
    present = compiled_methods(collected(Any[entrypoints...]))
    unused = setdiff!(Set{Method}(Iterators.flatten(Iterators.map(reachable, generic))), present)
    stubs = collect(filter(has_generic_version, unused))
    Core.println(Core.stderr, "[whisk] ", length(stubs), " of ", length(unused), " unused more specific methods kept as stubs")
    append!(entrypoints, map(generic_version, stubs))
    foreach(make_stub!, stubs)
    return
end

end # module WhiskGeneric
