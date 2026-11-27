# Making the calls between C files agree, for libraries whose declarations do not.
#
# C translated from Fortran (LAPACK, via f2c) declares the routines it calls by hand in
# every file, and the declarations drift: a subroutine is `int` in one file and `void`
# in another, an error handler takes the hidden length of its string argument or not.
# Native linkers do not look at types, and the calling conventions absorb such
# differences. The wasm linker refuses two types for one function.
#
# The remedy is the one `ccall.jl` applies to Julia's `ccall`s, which are hand-written
# declarations too: compare each call with the definition and convert what is harmless.
# It runs when the runtime is built, on the library's LLVM bitcode.

"The wasm signature of a function of LLVM type `type`, or `nothing` if it has none of its own (it takes or returns values that are not a single wasm value)."
function wasm_signature(type::LLVM.FunctionType)
    LLVM.isvararg(type) && return nothing
    params = Union{Nothing,Symbol}[wasm_type(parameter) for parameter in parameters(type)]
    any(isnothing, params) && return nothing
    result = return_type(type)
    result isa LLVM.VoidType && return WasmSignature(Symbol[params...], Symbol[])
    wasm_type(result) === nothing && return nothing
    return WasmSignature(Symbol[params...], Symbol[wasm_type(result)])
end

"""
    unify_calls(bitcode, known = Dict(), target = WasmTarget()) -> objects, unresolved

Compile the LLVM bitcode modules `bitcode` (name => bytes) of one C library to wasm
objects (name => bytes), after making every call of a function agree with the type the
function is defined with: in `known`, the symbols of the libraries that come before
this one when a module is linked (as in a runtime's symbol index), or else in one of
the modules. Where both define a name, the linker takes the earlier library's.

`unresolved` lists the declarations that could not be made to agree, as
`"module: function"`: the function is passed around as a pointer, or its type has no
plain wasm signature.
"""
function unify_calls(bitcode::Vector{Pair{String,Vector{UInt8}}},
                     known::AbstractDict{String,<:Union{Nothing,WasmSignature}} = Dict{String,Nothing}(),
                     target::WasmTarget = WasmTarget())
    @dispose ctx = Context() begin
        tm = machine(target)
        modules = [name => parse(LLVM.Module, bytes) for (name, bytes) in bitcode]
        defined = Dict{String,WasmSignature}()
        for (name, signature) in known
            signature === nothing || (defined[name] = signature)
        end
        for (_, mod) in modules, f in functions(mod)
            LLVM.isdeclaration(f) && continue
            signature = wasm_signature(function_type(f))
            signature === nothing || get!(defined, LLVM.name(f), signature)
        end
        notes = Channel{String}(Inf)
        unresolved = String[]
        objects = Pair{String,Vector{UInt8}}[]
        for (name, mod) in modules
            for f in collect(functions(mod))
                LLVM.isdeclaration(f) && !LLVM.isintrinsic(f) || continue
                # a variadic declaration compiles to the function's type as it is
                LLVM.isvararg(function_type(f)) && continue
                symbol = LLVM.name(f)
                signature = get(defined, symbol, nothing)
                signature === nothing && continue
                wasm_signature(function_type(f)) == signature && continue
                unify_declaration!(mod, f, signature, notes) || push!(unresolved, "$name: $symbol")
            end
            push!(objects, name => convert(Vector{UInt8}, emit(tm, mod, LLVM.API.LLVMObjectFile)))
        end
        return objects, unresolved
    end
end

"""
Give the declaration `f` of `mod` the type `signature` of its definition, adapting the
calls of it ([`adapt_call!`](@ref)). Returns `false` and leaves `f` alone if that is
not possible.
"""
function unify_declaration!(mod::LLVM.Module, f::LLVM.Function, signature::WasmSignature, notes::Channel{String})
    symbol = LLVM.name(f)
    calls = LLVM.CallInst[]
    for use in uses(f)
        instruction = user(use)
        instruction isa LLVM.CallInst && LLVM.called_operand(instruction) == f || return false
        push!(calls, instruction)
    end
    type = LLVM.FunctionType(isempty(signature.results) ? LLVM.VoidType() : llvm_type(only(signature.results)),
                             LLVM.LLVMType[llvm_type(parameter) for parameter in signature.params])
    adapted = LLVM.CallInst[adapt_call!(call, symbol, signature, notes; coerced_struct_result = false) for call in calls]
    # a call adapt_call! could not handle keeps its own type and would still disagree
    all(call -> wasm_signature(LLVM.called_type(call)) == signature, adapted) || return false
    replacement = LLVM.Function(mod, "", type)
    replace_uses!(f, replacement)
    erase!(f)
    LLVM.name!(replacement, symbol)
    return true
end
