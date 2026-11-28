# Binding `ccall`s at build time.
#
# In an ahead-of-time image Julia binds `ccall(:name, ...)` lazily: the first call asks
# the dynamic linker for the symbol (`jl_load_and_lookup(library, "name", handle)`),
# caches the pointer in a global, and every call goes through that cache. A wasm module
# has no dynamic linker and no symbol table at run time, but it does not need them:
# everything it can ever call is linked into it. So each lookup whose symbol the
# runtime (or libc) defines is replaced by the symbol itself, and the linker resolves
# it. The call becomes a direct call, and unused runtime functions can be dropped.
#
# Symbols the module does not contain stay as run-time lookups, which fail with an
# error naming the symbol if that code is ever executed.
#
# A wasm call must agree exactly with the type of its callee, where native calling
# conventions forgive an `int` result declared as `Int`, or a result that is ignored.
# The runtime's symbol index records the type of every C function, so each bound call
# is checked against it, and the differences that are harmless natively are converted
# at the call site. A call that cannot be made to fit is an error at build time.

const LOOKUP_FUNCTIONS = ("ijl_load_and_lookup", "jl_load_and_lookup")

"""
    defined_name(runtime, name) -> String or nothing

The name under which `runtime` defines the C symbol that Julia code calls `name`, or
`nothing` if it has none. A function that libjulia exports is defined in the runtime
with an `i` in front (`ijl_gc_counted_malloc`; jl_exported_funcs.inc), and code may
still ask for it by its public name (`cglobal(:jl_gc_counted_malloc)`). The lookup at
run time knows that too (`whisk_find_symbol` in substrate/src/whisk_dl.c).
"""
function defined_name(runtime::Runtime, name::AbstractString)
    haskey(runtime.symbols, name) && return String(name)
    internal = "i" * name
    startswith(name, "jl_") && haskey(runtime.symbols, internal) && return internal
    return nothing
end

"""
    CcallBindings(modules, runtime)

The foreign symbols a set of image modules binds lazily: for every pointer cache
(a `ccall_*` global or the slot of a `jlplt_*` stub) the name of the symbol it will
hold, restricted to symbols `runtime` provides.

The caches and the symbol-name strings are shared between the code shards of an image,
so they are collected over all modules before any single one is rewritten.
"""
struct CcallBindings
    "pointer-cache global name → C symbol name"
    caches::Dict{String,String}
    "name of a symbol-name string global → the string"
    names::Dict{String,String}
    "calls found to pass fewer arguments than their C function takes"
    notes::Channel{String}
end

function CcallBindings(modules::Vector{Vector{UInt8}}, runtime::Runtime)
    # One module at a time, each in an LLVM context of its own that is freed again: an
    # image is too large to hold parsed as a whole. First the strings, which a lookup
    # in another module may name; then the lookups.
    names = Dict{String,String}()
    for bitcode in modules
        @dispose ctx = Context() begin
            mod = parse(LLVM.Module, bitcode)
            for gv in globals(mod)
                LLVM.isdeclaration(gv) && continue
                text = constant_string(initializer(gv))
                text === nothing || (names[name(gv)] = text)
            end
        end
    end
    caches = Dict{String,String}()
    for bitcode in modules
        @dispose ctx = Context() begin
            mod = parse(LLVM.Module, bitcode)
            for lookup in lookup_calls(mod)
                symbol = looked_up(lookup, names, runtime)
                symbol === nothing && continue
                for cache in caches_of(lookup)
                    caches[name(cache)] = symbol
                end
            end
        end
    end
    return CcallBindings(caches, names, Channel{String}(Inf))
end

"The runtime's symbol that `lookup` asks for, or `nothing` if the runtime does not have it."
function looked_up(lookup::LLVM.CallInst, names::Dict{String,String}, runtime::Runtime)
    asked_for = get(names, name(operands(lookup)[2]), nothing)
    return asked_for === nothing ? nothing : defined_name(runtime, asked_for)
end

"The contents of a constant C string, or `nothing` for any other constant."
function constant_string(value::LLVM.Value)
    value isa LLVM.ConstantDataArray || return nothing
    LLVM.API.LLVMIsConstantString(value) != 0 || return nothing
    len = Ref{Csize_t}(0)
    data = LLVM.API.LLVMGetAsString(value, len)
    return String(rstrip(unsafe_string(Ptr{UInt8}(data), len[]), '\0'))
end

"All calls of the run-time symbol lookup in `mod` with a constant symbol name."
function lookup_calls(mod::LLVM.Module)
    calls = LLVM.CallInst[]
    for lookup_name in LOOKUP_FUNCTIONS
        haskey(functions(mod), lookup_name) || continue
        for use in uses(functions(mod)[lookup_name])
            call = user(use)
            call isa LLVM.CallInst && operands(call)[2] isa LLVM.GlobalVariable && push!(calls, call)
        end
    end
    return calls
end

"""
The globals the result of `lookup` is cached in: the `ccall_*` cache it is stored to
directly and, inside a `jlplt_*` stub, the stub's slot, which receives the value
through a phi.
"""
function caches_of(lookup::LLVM.CallInst)
    caches = LLVM.GlobalVariable[]
    for value in (lookup, (user(use) for use in uses(lookup) if user(use) isa LLVM.PHIInst)...)
        for use in uses(value)
            store = user(use)
            store isa LLVM.StoreInst && operands(store)[1] == value || continue
            target = operands(store)[2]
            target isa LLVM.GlobalVariable && push!(caches, target)
        end
    end
    return caches
end

"""
    bind_ccalls!(mod, bindings, runtime) -> count

Replace the lazily bound foreign symbols of `mod` by direct references (see the file
header). Loads of a pointer cache become the symbol's address, the lookup that would
have filled the cache is removed, and the now constant "is it bound yet" test folds
away in the optimizer. Calls are made to agree with the type of the C function (see
[`adapt_call!`](@ref)).
"""
function bind_ccalls!(mod::LLVM.Module, bindings::CcallBindings, runtime::Runtime)
    count = 0
    # values that hold the symbol's address: loads of a cache, and the lookup results
    for (cache_name, symbol) in bindings.caches
        haskey(globals(mod), cache_name) || continue
        cache = globals(mod)[cache_name]
        for use in collect(uses(cache))
            instruction = user(use)
            if instruction isa LLVM.LoadInst
                bind_value!(mod, instruction, symbol, bindings, runtime)
                count += 1
            elseif instruction isa LLVM.StoreInst && operands(instruction)[2] == cache
                erase!(instruction)
            end
        end
    end
    for lookup in lookup_calls(mod)
        symbol = looked_up(lookup, bindings.names, runtime)
        symbol === nothing && continue
        bind_value!(mod, lookup, symbol, bindings, runtime)
        count += 1
    end
    return count
end

"Replace `value`, an instruction yielding the address of `symbol`, by the symbol."
function bind_value!(mod::LLVM.Module, value::LLVM.Instruction, symbol::String,
                     bindings::CcallBindings, runtime::Runtime)
    signature = runtime.symbols[symbol]
    target = if signature === nothing
        haskey(globals(mod), symbol) ? globals(mod)[symbol] : GlobalVariable(mod, LLVM.Int8Type(), symbol)
    else
        fixed_parameters = get(runtime.variadic, symbol, nothing)
        calls = [adapt_call!(call, symbol, signature, bindings.notes; fixed_parameters) for call in calls_through(value)]
        declare_function!(mod, symbol, isempty(calls) ? nothing : LLVM.called_type(first(calls)))
    end
    replace_uses!(value, target)
    erase!(value)
    return target
end

"Calls whose callee is `value`, directly or through the phi that merges it with the lookup."
function calls_through(value::LLVM.Value)
    calls = LLVM.CallInst[]
    for use in uses(value)
        instruction = user(use)
        if instruction isa LLVM.CallInst && LLVM.called_operand(instruction) == value
            push!(calls, instruction)
        elseif instruction isa LLVM.PHIInst
            append!(calls, calls_through(instruction))
        end
    end
    return calls
end

"""
The WebAssembly value type a C argument or result of LLVM type `type` is passed as, or
`nothing` for types that are not passed as one value (structs, vectors, 128-bit
integers).
"""
wasm_type(::LLVM.PointerType) = :i64
wasm_type(::LLVM.LLVMFloat) = :f32
wasm_type(::LLVM.LLVMDouble) = :f64
wasm_type(type::LLVM.IntegerType) = width(type) <= 32 ? :i32 : width(type) <= 64 ? :i64 : nothing
wasm_type(::LLVM.LLVMType) = nothing

has_argument_attribute(call::LLVM.CallInst, index::Integer, name::String) =
    LLVM.API.LLVMGetCallSiteEnumAttribute(call, index,
        LLVM.API.LLVMGetEnumAttributeKindForName(name, length(name))) != C_NULL

"""
    adapt_call!(call, symbol, signature, notes; fixed_parameters = nothing,
                coerced_struct_result = true) -> call

Make `call`, a `ccall` of the C function `symbol`, agree with the function's actual
type `signature`, and return the call that replaces it (or `call` itself if it fits).

A `ccall` states the C types by hand, and it is compiled for the calling convention
of the host. Native conventions hide what wasm does not:

* An integer of the wrong width arrives truncated or extended. The conversion is made
  explicit, sign-extending unless the argument is marked unsigned.
* A small struct is passed and returned in registers on the host. On wasm it is passed
  by pointer, and returned through a pointer passed as first argument. The call gets a
  stack slot for each.
* Surplus arguments are ignored, and missing ones are whatever the register holds.
  Surplus ones are dropped. Missing ones are passed as zero, and the call is noted in
  `notes`, since its declaration is wrong.
* An unused result is ignored. A declared result that the function does not have is
  zero, and the call is noted if it uses the result.

A call that expects a result from a function without one, or confuses integers and
floating point, reads garbage natively; that is an error here. Calls that pass other
types which are not a single wasm value (vectors, 128-bit integers) are left as they
are.

A variadic function is called with a variadic type after its `fixed_parameters`, the
number of parameters before the variable ones (see [`Runtime`](@ref), `variadic`).

`coerced_struct_result` says whether an integer result may stand for a small struct.
It does in a `ccall` compiled for the host (x86-64 returns a struct of 8 bytes as an
integer), where a function without result that takes one pointer more than the call
passes is therefore taken to return a struct through that pointer. C code compiled for
wasm states such a pointer itself, and there the same shape is just a result nobody
uses.
"""
function adapt_call!(call::LLVM.CallInst, symbol::String, signature::WasmSignature, notes::Channel{String};
                     fixed_parameters::Union{Nothing,Int} = nothing, coerced_struct_result::Bool = true)
    call_type = LLVM.called_type(call)
    arguments = collect(LLVM.arguments(call))
    result_type = return_type(call_type)
    returns_value = !(result_type isa LLVM.VoidType)
    passed = Union{Nothing,Symbol}[wasm_type(value_type(argument)) for argument in arguments]
    # structs the host passes in registers; everything else without a wasm type is not handled
    in_memory = Bool[passed[index] === nothing && is_register_struct(value_type(arguments[index]))
                     for index in eachindex(arguments)]
    any(index -> passed[index] === nothing && !in_memory[index], eachindex(arguments)) && return call
    length(signature.results) <= 1 || return call

    caller = LLVM.parent(LLVM.parent(call))
    mismatch(problem) = error("""
        the ccall of `$symbol` in $(name(caller)) does not match the C function: $problem.
        The call passes ($(join(passed, ','))) and expects $(returns_value ? result_type : "no result"); the function is $signature.""")
    variadic = fixed_parameters !== nothing
    parameters = signature.params
    # A struct the function writes through a pointer it takes as first argument. The
    # host returned it in registers: as an aggregate, or coerced to one integer.
    by_reference = !variadic && returns_value && isempty(signature.results) &&
                   length(parameters) == length(arguments) + 1 && first(parameters) === :i64 &&
                   (coerced_struct_result || wasm_type(result_type) === nothing)
    by_reference && (parameters = parameters[2:end])
    # A result that is declared and that the function does not have. Never looked at
    # (Fortran subroutines declared as `int` functions in C), it is no result. A call
    # that uses it reads whatever the register holds natively; it gets zero, and is
    # noted.
    missing_result = returns_value && !by_reference && isempty(signature.results)
    if missing_result
        wasm_type(result_type) === nothing && mismatch("the function returns nothing")
        isempty(uses(call)) || put!(notes, "`$symbol` returns nothing and is called for a result")
        returns_value = false
    end
    returns_value && !by_reference && wasm_type(result_type) === nothing && return call
    nfixed = variadic ? fixed_parameters : length(parameters)
    variadic && length(arguments) < nfixed &&
        mismatch("it passes $(length(arguments)) arguments where the variadic function has $nfixed fixed ones")

    pointer = LLVM.PointerType(LLVM.Int8Type())
    if any(in_memory)
        # a struct takes the place of one pointer parameter; anything else is a mismatch
        # this cannot resolve, and the linker reports it
        variadic || length(arguments) == nfixed || return call
        all(index -> !in_memory[index] || (index <= nfixed && parameters[index] === :i64), eachindex(arguments)) ||
            return call
    end
    wanted_parameters = LLVM.LLVMType[
        index <= length(arguments) && in_memory[index] ? pointer :
        index <= length(arguments) && passed[index] == parameters[index] ?
            value_type(arguments[index]) : llvm_type(parameters[index])
        for index in 1:nfixed]
    wanted_result = if by_reference || isempty(signature.results)
        LLVM.VoidType()
    elseif returns_value && wasm_type(result_type) == only(signature.results)
        result_type
    else
        llvm_type(only(signature.results))
    end
    wanted_type = LLVM.FunctionType(wanted_result, by_reference ? [pointer; wanted_parameters] : wanted_parameters;
                                    vararg = variadic)
    wanted_type == call_type && (variadic || length(arguments) == nfixed) && return call
    # surplus arguments are common and harmless (Fortran's hidden string lengths, which a
    # C implementation of BLAS does not take); missing ones mean a wrong declaration
    variadic || length(arguments) >= nfixed ||
        put!(notes, "`$symbol` is called with $(length(arguments)) arguments and takes $nfixed")

    slot = by_reference ? stack_slot!(caller, result_type) : nothing
    replacement, result = @dispose builder = IRBuilder() begin
        position!(builder, call)
        converted = LLVM.Value[
            index > length(arguments) ? LLVM.null(wanted_parameters[index]) :
            in_memory[index] ? spill!(builder, caller, arguments[index]) :
                convert_value!(builder, arguments[index], wanted_parameters[index];
                               signed = !has_argument_attribute(call, index, "zeroext"), mismatch)
            for index in 1:nfixed]
        variadic && append!(converted, arguments[nfixed+1:end])
        by_reference && pushfirst!(converted, slot)
        new_call = call!(builder, wanted_type, LLVM.called_operand(call), converted,
                         collect(LLVM.operand_bundles(call)))
        LLVM.callconv!(new_call, LLVM.callconv(call))
        new_call, by_reference ? load!(builder, result_type, slot) :
                  returns_value ? convert_value!(builder, new_call, result_type; signed = true, mismatch) :
                  nothing
    end
    result === nothing || replace_uses!(call, result)
    missing_result && replace_uses!(call, LLVM.null(result_type))
    erase!(call)
    return replacement
end

"""
Whether the host passes a value of `type` to C in registers although it is a struct:
Julia's `ccall` hands such a value over as an aggregate of the register parts.
"""
is_register_struct(type::LLVM.StructType) = length(elements(type)) >= 2
is_register_struct(type::LLVM.ArrayType) = length(type) >= 2
is_register_struct(::LLVM.LLVMType) = false

"A stack slot in `f` for a value of `type` that crosses to C through a pointer."
function stack_slot!(f::LLVM.Function, type::LLVM.LLVMType)
    @dispose builder = IRBuilder() begin
        position!(builder, first(instructions(first(blocks(f)))))
        slot = alloca!(builder, type)
        # C may assume the strictest alignment a struct can have
        alignment!(slot, 16)
        slot
    end
end

"Store `value` in a stack slot of `f` and return the slot's address."
function spill!(builder::IRBuilder, f::LLVM.Function, value::LLVM.Value)
    slot = stack_slot!(f, value_type(value))
    store!(builder, value, slot)
    return slot
end

function llvm_type(type::Symbol)
    type === :i32 && return LLVM.Int32Type()
    type === :i64 && return LLVM.Int64Type()
    type === :f32 && return LLVM.FloatType()
    type === :f64 && return LLVM.DoubleType()
    error("no C type is passed as wasm $type")
end

"The type of a function that has the wasm `signature`."
function llvm_type(signature::WasmSignature)
    result = isempty(signature.results) ? LLVM.VoidType() : llvm_type(only(signature.results))
    return LLVM.FunctionType(result, LLVM.LLVMType[llvm_type(parameter) for parameter in signature.params])
end

"Convert an integer or pointer `value` to the integer or pointer type `wanted`."
function convert_value!(builder::IRBuilder, value::LLVM.Value, wanted::LLVM.LLVMType; signed::Bool, mismatch)
    have = value_type(value)
    have == wanted && return value
    if have isa LLVM.PointerType
        return convert_value!(builder, ptrtoint!(builder, value, LLVM.Int64Type()), wanted; signed, mismatch)
    elseif wanted isa LLVM.PointerType
        return inttoptr!(builder, convert_value!(builder, value, LLVM.Int64Type(); signed, mismatch), wanted)
    end
    have isa LLVM.IntegerType && wanted isa LLVM.IntegerType ||
        mismatch("a value of type $have cannot stand in for one of type $wanted")
    width(have) > width(wanted) && return trunc!(builder, value, wanted)
    return signed ? sext!(builder, value, wanted) : zext!(builder, value, wanted)
end

function declare_function!(mod::LLVM.Module, symbol::String, type::Union{Nothing,LLVM.FunctionType})
    haskey(functions(mod), symbol) && return functions(mod)[symbol]
    # a symbol whose address is taken but never called here needs no particular type
    return LLVM.Function(mod, symbol, something(type, LLVM.FunctionType(LLVM.VoidType())))
end
