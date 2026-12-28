# A call the compiler cannot resolve needs a target that the warm-up reached. The program's
# callbacks may call library functions the warm-up never ran. If such a function makes an
# open call for which no target at all is in the image, it is going to fail there.

module WhiskUnseen

using Base: Compiler
using Core: CodeInfo, CodeInstance, MethodInstance

call_of(statement) = Meta.isexpr(statement, :(=)) ? statement.args[2] : statement
instance(edge) = edge isa CodeInstance ? Compiler.get_ci_mi(edge) : edge
is_inside(part::Module, whole::Module) = part === whole || (Base.moduleroot(part) !== part && is_inside(parentmodule(part), whole))

function inferred_code(infos)
    code, last = IdDict{MethodInstance,CodeInfo}(), nothing
    for info in infos
        info isa CodeInstance ? (last = Compiler.get_ci_mi(info)) : info isa CodeInfo && last isa MethodInstance && (code[last] = info)
    end
    return code
end

argument_type(x, info, sparams) = x isa Expr ? Any : Compiler.widenconst(Compiler.argextype(x, info, sparams))

"The signatures of the calls in `info` whose target is only found at run time."
function open_calls(info::CodeInfo, caller::MethodInstance)
    sparams = Compiler.sptypes_from_meth_instance(caller)
    calls = Tuple{Int,Any}[]
    for (index, statement) in enumerate(info.code)
        call = call_of(statement)
        Meta.isexpr(call, :call) || continue
        types = Any[argument_type(arg, info, sparams) for arg in call.args]
        any(T -> T === Union{}, types) && continue
        target = first(types)
        target isa DataType && isconcretetype(target) && !(target <: Core.Builtin) && push!(calls, (index, Tuple{types...}))
    end
    return calls
end

function targets_by_function(code)
    targets = IdDict{Any,Vector{Any}}()
    for caller in keys(code)
        signature = Base.unwrap_unionall(caller.specTypes)
        isempty(signature.parameters) || push!(get!(targets, first(signature.parameters), Any[]), caller.specTypes)
    end
    return targets
end
has_target(targets, signature) = any(target -> typeintersect(target, signature) !== Union{}, get(targets, first(signature.parameters), Any[]))

"""
The open calls without a target that the functions of `program` reach, as pairs of the place
in the program (caller and statement) and the signature.
"""
function unseen_calls(infos, program::Module)
    code = inferred_code(infos)
    targets, seen = targets_by_function(code), Base.IdSet{MethodInstance}()
    in_program(caller) = caller.def isa Method && is_inside(caller.def.module, program)
    pending = Any[(caller, nothing) for caller in keys(code) if in_program(caller)]
    found = Any[]
    while !isempty(pending)
        caller, place = popfirst!(pending)
        (caller in seen || !haskey(code, caller)) && continue
        push!(seen, caller)
        info = code[caller]
        place_of(index) = in_program(caller) ? (caller, index) : place
        for (index, signature) in open_calls(info, caller)
            has_target(targets, signature) || push!(found, (place_of(index), signature))
        end
        for (index, statement) in enumerate(info.code)
            call = call_of(statement)
            Meta.isexpr(call, :invoke) && push!(pending, (instance(call.args[1]), place_of(index)))
        end
    end
    return [(line(code[caller], caller, index), signature) for ((caller, index), signature) in found]
end

function line(info::CodeInfo, caller::MethodInstance, index::Int)
    frames = Compiler.IRShow.buildLineInfoNode(info.debuginfo, caller, index)
    place = findlast(frame -> frame.file === caller.def.file, frames)
    return place === nothing ? (caller.def.file, Int(caller.def.line)) : (frames[place].file, Int(frames[place].line))
end

function shown(signature)
    target, arguments... = signature.parameters
    name = isdefined(target, :instance) ? nameof(target.instance) : target
    return string(name, "(", join(("::" * string(T) for T in arguments), ", "), ")")
end

function report(infos, program::Module)
    lines = Dict{Any,Set{Any}}()
    for (line, signature) in unseen_calls(infos, program); push!(get!(lines, line, Set{Any}()), signature); end
    for ((file, line), signatures) in lines, signature in signatures
        Core.println(Core.stderr, "[whisk] ", basename(String(file)), ":", line, " can reach a call without a target in the module, the warm-up made none like it: ", shown(signature))
    end
end

end # module WhiskUnseen
