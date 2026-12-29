# A C function the module does not contain fails when it is called. The build knows which
# ones the program's packages call, so it says so.

module WhiskForeign

using Base: Compiler
using Core: CodeInfo, CodeInstance, MethodInstance

const RUNTIME_SYMBOLS = Set{String}()
load_symbols!(file::String) = union!(RUNTIME_SYMBOLS, (String(first(split(line, ' '))) for line in eachline(file)))

name_of(::Any) = nothing
name_of(name::Symbol) = String(name)
name_of(name::String) = name
name_of(name::QuoteNode) = name_of(name.value)
name_of(target::Tuple) = name_of(first(target))
name_of(target::Expr) = Meta.isexpr(target, :tuple) ? name_of(first(target.args)) : nothing      # (name, library)

provided(name::String) = any(candidate -> candidate in RUNTIME_SYMBOLS, (name, "i" * name, "_" * name))
# (their missing functions, such as those of sockets, are known and would hide the program's own)
comes_with_julia(mod::Module) = (root = Base.moduleroot(mod); root in (Base, Core) || occursin(joinpath("stdlib", "v$(VERSION.major).$(VERSION.minor)"), something(pathof(root), "")))

function missing_functions(infos)
    found = Dict{String,Set{String}}()
    caller = nothing
    for info in infos
        info isa CodeInstance && (caller = Compiler.get_ci_mi(info).def)
        info isa CodeInfo && caller isa Method && !comes_with_julia(caller.module) || continue
        for statement in info.code
            call = Meta.isexpr(statement, :(=)) ? statement.args[2] : statement
            Meta.isexpr(call, :foreigncall) || continue
            name = name_of(call.args[1])
            name === nothing || provided(name) || push!(get!(found, name, Set{String}()), string(caller.module, ".", caller.name))
        end
    end
    return found
end

function report(infos)
    for (name, callers) in sort!(collect(missing_functions(infos)); by = first)
        Core.println(Core.stderr, "[whisk] the C function `", name, "` is not part of the module; called by ", join(sort!(collect(callers)), ", "))
    end
end

end # module WhiskForeign
