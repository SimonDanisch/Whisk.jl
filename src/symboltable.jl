# The module's symbols by name.
#
# A wasm module has no symbol table at run time, and one that only runs what was compiled
# into it needs none: its `ccall`s were bound when it was built (`ccall.jl`). A module
# that runs code it has never seen (an untrimmed image, whose interpreter makes foreign
# calls itself) must be able to find a function by the name a `ccall` gives. It is linked
# with the table built here: every symbol of the runtime's archives with its address
# and, for functions, its type, sorted by name. The runtime searches it in `jl_dlsym`
# (substrate/src/whisk_dl.c) and checks interpreted foreign calls against the types
# (substrate/src/whisk_ffi.c), as `ccall.jl` does for compiled ones.
#
# Taking the address of every function also keeps all of them in the module, which is
# the point: the linker can no longer know what will be called.

"""
The letter of a wasm value type in a symbol's signature string, shared with the
runtime's foreign-call code (substrate/src/whisk_ffi.c) and the host's trampolines.
"""
signature_letter(type::Symbol) =
    type === :i32 ? 'i' : type === :i64 ? 'j' : type === :f32 ? 'f' : type === :f64 ? 'd' :
    error("no signature letter for the wasm type $type")

"""
    signature_string(signature, fixed_parameters = nothing) -> String

The type of a C function as the runtime reads it: the letter of its result (`v` for
none) followed by the letters of its parameters. A variadic function, one with a
number of `fixed_parameters`, ends in `.` in place of the pointer parameter its
variable arguments are passed through.
"""
function signature_string(signature::WasmSignature, fixed_parameters::Union{Nothing,Int} = nothing)
    result = isempty(signature.results) ? 'v' : signature_letter(only(signature.results))
    params = signature_letter.(signature.params)
    fixed_parameters === nothing || (params = [params[1:fixed_parameters]; '.'])
    return string(result, params...)
end

"""
    symbol_table(runtime, target = WasmTarget(); compiler = false) -> Vector{UInt8}

A wasm object defining `whisk_symbols`, an array of `{name, address, signature}` for
every symbol `runtime` provides, sorted by name as `strcmp` orders them, and
`whisk_symbol_count`. The signature ([`signature_string`](@ref)) is null for data.
With `compiler`, for a module that is linked with the compiler, the table also has
what that offers by name ([`compiler_symbols`](@ref)).

Each function is declared with its actual wasm type (the runtime's symbol index records
it): the linker rejects a reference whose type differs from the definition's.
"""
function symbol_table(runtime::Runtime, target::WasmTarget = WasmTarget(); compiler::Bool = false, only::Union{Nothing,Regex} = nothing)
    # where both define a name, the runtime's is the one the linker takes
    symbols = compiler ? merge(Dict{String,Union{Nothing,WasmSignature}}(compiler_symbols(runtime)), runtime.symbols) :
              runtime.symbols
    only === nothing || (symbols = filter(entry -> occursin(only, first(entry)), symbols))
    @dispose ctx = Context() begin
        tm = machine(target)
        mod = LLVM.Module("whisk_symbols")
        mod.triple = target.triple
        mod.datalayout = LLVM.DataLayout(tm)
        pointer = LLVM.PointerType(LLVM.Int8Type())
        # a private, unnamed string constant (unnamed, so that it cannot take the name
        # of a symbol of the runtime)
        function literal(text::String)
            value = ConstantDataArray(LLVM.Int8Type(), UInt8[codeunits(text); 0x00])
            global_value = GlobalVariable(mod, value.value_type, "")
            global_value.initializer = value
            global_value.constant = true
            global_value.linkage = LLVM.Linkage.Private
            return global_value
        end
        signatures = Dict{String,LLVM.GlobalVariable}()
        entries = LLVM.Constant[]
        # `sort!` orders strings by their bytes, like strcmp
        for name in sort!(collect(keys(symbols)))
            signature = symbols[name]
            entry = if signature === nothing
                LLVM.Constant[literal(name), GlobalVariable(mod, LLVM.Int8Type(), name), LLVM.null(pointer)]
            else
                letters = signature_string(signature, get(runtime.variadic, name, nothing))
                LLVM.Constant[literal(name), LLVM.Function(mod, name, llvm_type(signature)),
                              get!(() -> literal(letters), signatures, letters)]
            end
            push!(entries, ConstantStruct(entry))
        end
        table = ConstantArray(first(entries).value_type, entries)
        symbols = GlobalVariable(mod, table.value_type, "whisk_symbols")
        symbols.initializer = table
        symbols.constant = true
        count = GlobalVariable(mod, LLVM.Int64Type(), "whisk_symbol_count")
        count.initializer = ConstantInt(LLVM.Int64Type(), length(entries))
        count.constant = true
        return convert(Vector{UInt8}, LLVM.emit(tm, mod, LLVM.API.LLVMObjectFile))
    end
end
