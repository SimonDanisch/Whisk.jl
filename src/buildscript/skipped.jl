# When functions call each other in a circle, inference can refer to one of them only as a
# method, not as inferred code. Julia's collection of what a trimmed image needs
# (`Compiler.collectinvokes!`) passes over such a direct call, and the module fails at it
# with a `MissingCodeError`. So collect once before, and make what was passed over an
# entry point, until nothing is.
#
# It also finds the function of a task only where that function is created. One without
# captured variables is a constant, as in `@async println("done")`, and never created.

module WhiskSkipped

using Base: Compiler
using Core: CodeInfo, CodeInstance, MethodInstance

function collected(methods::Vector{Any})
    world = Base.get_world_counter()
    interpreter() = Compiler.NativeInterpreter(world; inf_params = Compiler.InferenceParams(; force_enable_inference = true))
    direct = Compiler.CompilationQueue(; interp = interpreter())
    latest = Compiler.CompilationQueue(; interp = interpreter())
    append!(direct, methods)
    infos = Compiler.compile!([], direct; invokelatest_queue = latest, external_linkage = false)
    return Compiler.compile!(infos, latest; invokelatest_queue = latest, external_linkage = false)
end

instance(edge::MethodInstance) = edge
instance(edge::CodeInstance) = Compiler.get_ci_mi(edge)

function called_directly(info::CodeInfo)
    statements = Any[Meta.isexpr(statement, :(=)) ? statement.args[2] : statement for statement in info.code]
    invokes = filter(statement -> Meta.isexpr(statement, (:invoke, :invoke_modify)), statements)
    return MethodInstance[instance(invoke.args[1]) for invoke in invokes]
end

creates_task(statement) = Meta.isexpr(statement, :foreigncall) && occursin("jl_new_task", string(statement.args[1]))

function constant_tasks(info::CodeInfo)
    statements = Any[Meta.isexpr(statement, :(=)) ? statement.args[2] : statement for statement in info.code]
    functions = Any[statement.args[6] for statement in statements if creates_task(statement)]
    constants = Any[f isa QuoteNode ? f.value : f for f in functions]
    return MethodInstance[Base.method_instance(f, ()) for f in constants if f isa Function && hasmethod(f, Tuple{})]
end

function skipped(methods::Vector{Any})
    infos = collected(methods)
    present = Set{MethodInstance}(instance(info) for info in infos if info isa CodeInstance)
    called = Set{MethodInstance}()
    for info in infos
        info isa CodeInfo && union!(called, called_directly(info), constant_tasks(info))
    end
    return setdiff!(called, present)
end

"""
Make the methods that Julia's collection passes over entry points of the image.

A recursion whose argument types grow with its depth, such as `path!((keys..., key))`, would
go on forever. So of every method only the versions found first are added; the version for
arguments of any type takes the rest, in an image that has them (generic.jl).
"""
function add_entrypoints!()
    entrypoints = Compiler._entrypoint_mis
    methods, count = Set{Method}(), 0
    while true
        new = filter!(instance -> !(instance.def in methods), skipped(Any[entrypoints...]))
        isempty(new) && break
        union!(methods, (instance.def for instance in new))
        count += length(new)
        append!(entrypoints, new)
    end
    Core.println(Core.stderr, "[whisk] ", count, " methods called in circles made entry points")
    return count
end

end # module WhiskSkipped
