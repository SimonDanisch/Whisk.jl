# The module's symbols by name.
#
# A wasm module has no symbol table at run time, and one that only runs what was compiled
# into it needs none: its `ccall`s were bound when it was built (`ccall.jl`). A module
# that runs code it has never seen (an untrimmed image, whose interpreter makes foreign
# calls itself) must be able to find a function by the name a `ccall` gives. It is linked
# with the table built here: every symbol of the runtime's archives with its address,
# sorted by name, which the runtime searches in `jl_dlsym` (substrate/src/whisk_dl.c).
#
# Taking the address of every function also keeps all of them in the module, which is
# the point: the linker can no longer know what will be called.

"""
    symbol_table(runtime, target = WasmTarget()) -> Vector{UInt8}

A wasm object defining `whisk_symbols`, an array of `{name, address}` for every symbol
`runtime` provides, sorted by name as `strcmp` orders them, and `whisk_symbol_count`.

Each function is declared with its actual wasm type (the runtime's symbol index records
it): the linker rejects a reference whose type differs from the definition's.
"""
function symbol_table(runtime::Runtime, target::WasmTarget = WasmTarget())
    @dispose ctx = Context() begin
        tm = machine(target)
        mod = LLVM.Module("whisk_symbols")
        triple!(mod, target.triple)
        datalayout!(mod, string(DataLayout(tm)))
        entries = LLVM.Constant[]
        # `sort!` orders strings by their bytes, like strcmp
        for name in sort!(collect(keys(runtime.symbols)))
            signature = runtime.symbols[name]
            address = if signature === nothing
                GlobalVariable(mod, LLVM.Int8Type(), name)
            else
                result = isempty(signature.results) ? LLVM.VoidType() : llvm_type(only(signature.results))
                LLVM.Function(mod, name, LLVM.FunctionType(result, LLVM.LLVMType[llvm_type(type) for type in signature.params]))
            end
            text = ConstantDataArray(LLVM.Int8Type(), UInt8[codeunits(name); 0x00])
            # unnamed, so that it cannot take the name of a symbol of the runtime
            label = GlobalVariable(mod, value_type(text), "")
            initializer!(label, text)
            constant!(label, true)
            linkage!(label, LLVM.API.LLVMPrivateLinkage)
            push!(entries, ConstantStruct(LLVM.Constant[label, address]))
        end
        table = ConstantArray(value_type(first(entries)), entries)
        symbols = GlobalVariable(mod, value_type(table), "whisk_symbols")
        initializer!(symbols, table)
        constant!(symbols, true)
        count = GlobalVariable(mod, LLVM.Int64Type(), "whisk_symbol_count")
        initializer!(count, ConstantInt(LLVM.Int64Type(), length(entries)))
        constant!(count, true)
        return convert(Vector{UInt8}, emit(tm, mod, LLVM.API.LLVMObjectFile))
    end
end
