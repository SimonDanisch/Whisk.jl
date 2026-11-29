# IR passes that adapt Julia's host-generated code to wasm.
#
# Julia's own passes do the optimization and the GC lowering (see retarget.jl). The
# passes here cover the few places where Julia's native code generation assumes a
# property of the host that wasm does not have.

const FUNCTION_INDEX = reinterpret(LLVM.API.LLVMAttributeIndex, Int32(-1))

"""
    strip_host_attributes!(mod)

Remove the host CPU name and feature list Julia attaches to every function. They
describe the machine that built the image and would otherwise be handed to the wasm
backend.
"""
function strip_host_attributes!(mod::LLVM.Module)
    for f in functions(mod), attribute in ("target-cpu", "target-features", "tune-cpu")
        LLVM.API.LLVMRemoveStringAttributeAtIndex(f, FUNCTION_INDEX, attribute, length(attribute))
    end
    return mod
end

"""
    untail_struct_calls!(mod) -> count

Take the `tail` mark off every call that passes a struct by value (`byval`); returns
how many there were.

The copy of such a struct is in the caller's stack frame. A wasm tail call gives that
frame up before the callee runs, and up to LLVM 20 the WebAssembly backend makes one
all the same: the callee then reads its argument from memory that its own frame is
about to overwrite. (LLVM 21 refuses: "WebAssembly does not support tail calling with
byval arguments".) Julia's own calls pass structs by reference, so this is about C
code that reaches the module as bitcode; C code compiled by clang is compiled without
automatic tail calls for the same reason (substrate/env.sh).
"""
function untail_struct_calls!(mod::LLVM.Module)
    byval = LLVM.API.LLVMGetEnumAttributeKindForName("byval", 5)
    count = 0
    for f in functions(mod), block in blocks(f), instruction in instructions(block)
        instruction isa LLVM.CallInst && LLVM.istailcall(instruction) || continue
        passes_struct = any(eachindex(LLVM.arguments(instruction))) do index
            LLVM.API.LLVMGetCallSiteEnumAttribute(instruction, LLVM.API.LLVMAttributeIndex(index), byval) != C_NULL
        end
        passes_struct || continue
        LLVM.tailcall!(instruction, false)
        count += 1
    end
    return count
end

"""
    retarget_multiversioning!(mod, target)

Point the image's multiversioning description at the wasm target.

Julia records in each module which CPU targets the image is compiled for
(`julia.mv.specs`); its multiversioning pass, which also builds the image's function
tables, stamps the first target's CPU name and features onto every function. The image
was emitted on the host for the host CPU, so that entry is rewritten to the one wasm
target. An image compiled for several CPU targets cannot be retargeted.
"""
function retarget_multiversioning!(mod::LLVM.Module, target)
    haskey(flags(mod), "julia.mv.specs") || return mod
    specs = operands(flags(mod)["julia.mv.specs"])
    length(specs) == 1 ||
        error("the image was built for $(length(specs)) CPU targets; Whisk needs exactly one")
    spec = Value(specs[1])
    LLVM.API.LLVMReplaceMDNodeOperandWith(spec, 0, MDString("generic"))
    LLVM.API.LLVMReplaceMDNodeOperandWith(spec, 1, MDString(target.features))
    return mod
end

"""
    drop_host_cpu_hints!(mod) -> count

Remove the inline assembly Julia emits for `jl_cpu_pause`/`jl_cpu_suspend`/`jl_cpu_wake`
(spin-loop hints such as x86 `pause` or ARM `wfe`). They are instructions of the host
CPU and have no effect on program state; wasm has no equivalent. Any other inline
assembly cannot be translated and is an error.
"""
function drop_host_cpu_hints!(mod::LLVM.Module)
    hints = ("pause", "wfe", "sev", "yield", "isb", "nop", "")
    count = 0
    for f in functions(mod), block in blocks(f), instruction in collect(instructions(block))
        instruction isa LLVM.CallInst || continue
        callee = LLVM.called_operand(instruction)
        callee isa LLVM.InlineAsm || continue
        assembly = strip(unsafe_string(LLVM.API.LLVMGetInlineAsmAsmString(callee, Ref{Csize_t}(0))))
        assembly in hints ||
            error("cannot retarget host inline assembly \"$assembly\" in $(name(f)) to wasm")
        erase!(instruction)
        count += 1
    end
    return count
end

"""
    declare_runtime_functions!(mod, runtime) -> count

Declare as a function what the image declares as data and the runtime defines as a
function.

Native code takes the address of a function and of a variable the same way, and the
image of Julia 1.13 names the function that unpacks it through a variable
(`jl_image_unpack_uncomp`, in aotcompile.cpp). The address of a wasm function is its
index in the function table, which only a reference to a function symbol gives.
"""
function declare_runtime_functions!(mod::LLVM.Module, runtime::Runtime)
    count = 0
    for variable in collect(globals(mod))
        LLVM.isdeclaration(variable) || continue
        symbol = name(variable)
        # `nothing` for data, and for what the runtime does not define
        signature = get(runtime.symbols, symbol, nothing)
        signature === nothing && continue
        name!(variable, "")
        replace_uses!(variable, LLVM.Function(mod, symbol, llvm_type(signature)))
        erase!(variable)
        count += 1
    end
    return count
end

"""
    lower_setjmp!(mod) -> count

Rename the `setjmp` Julia's exception-handler lowering calls to the plain C `setjmp`.

A Julia `try` block enters with `setjmp` on the handler's jump buffer; `throw` is a
`longjmp` to it. Julia's `LowerExcHandlers` pass names the `setjmp` variant of the
*host* platform (`__sigsetjmp(buf, 0)` on Linux, `sigsetjmp` elsewhere on Unix,
`jl_setjmp(buf)` on Windows). LLVM's WebAssembly backend implements `setjmp`/`longjmp`
on wasm exception handling and recognizes exactly the function named `setjmp`, so the
call is rewritten to that, dropping the signal-mask argument.
"""
function lower_setjmp!(mod::LLVM.Module)
    i32 = LLVM.Int32Type()
    ptr = LLVM.PointerType(LLVM.Int8Type())
    setjmp_type = LLVM.FunctionType(i32, [ptr])
    count = 0
    for host_name in ("__sigsetjmp", "sigsetjmp", "_setjmp", "jl_setjmp", "ijl_setjmp")
        haskey(functions(mod), host_name) || continue
        host_setjmp = functions(mod)[host_name]
        setjmp = if haskey(functions(mod), "setjmp")
            functions(mod)["setjmp"]
        else
            f = LLVM.Function(mod, "setjmp", setjmp_type)
            push!(function_attributes(f), EnumAttribute("returns_twice", 0))
            push!(function_attributes(f), EnumAttribute("nounwind", 0))
            f
        end
        for use in collect(uses(host_setjmp))
            call = user(use)::LLVM.CallInst
            replacement = @dispose builder = IRBuilder() begin
                position!(builder, call)
                call!(builder, setjmp_type, setjmp, [first(arguments(call))])
            end
            push!(function_attributes(replacement), EnumAttribute("returns_twice", 0))
            replace_uses!(call, replacement)
            erase!(call)
            count += 1
        end
        erase!(host_setjmp)
    end
    return count
end

"""
    freeze_float16!(mod) -> count

Freeze `Float16` values as `Float32`.

LLVM 18's WebAssembly backend cannot select a `freeze` of a `half` (it stops with "Do
not know how to promote this operator's result"), and a form that freezes the bits as
an integer is folded back into exactly that. Widening to `float` and narrowing again
is exact for every `Float16` value, except that a signaling NaN comes back quiet.
"""
function freeze_float16!(mod::LLVM.Module)
    half = LLVM.HalfType()
    count = 0
    for f in functions(mod), block in blocks(f), instruction in collect(instructions(block))
        instruction isa LLVM.FreezeInst || continue
        type = value_type(instruction)
        wide = if type == half
            LLVM.FloatType()
        elseif type isa LLVM.VectorType && eltype(type) == half
            LLVM.VectorType(LLVM.FloatType(), length(type))
        else
            continue
        end
        replacement = @dispose builder = IRBuilder() begin
            position!(builder, instruction)
            widened = fpext!(builder, operands(instruction)[1], wide)
            frozen = LLVM.Instruction(LLVM.API.LLVMBuildFreeze(builder, widened, ""))
            fptrunc!(builder, frozen, type)
        end
        replace_uses!(instruction, replacement)
        erase!(instruction)
        count += 1
    end
    return count
end

"Whether a value of `type` is or contains a pointer that the garbage collector tracks (address space 10)."
holds_tracked_pointer(type::LLVM.PointerType) = LLVM.addrspace(type) == 10
holds_tracked_pointer(type::LLVM.StructType) = any(holds_tracked_pointer, elements(type))
holds_tracked_pointer(type::Union{LLVM.ArrayType,LLVM.VectorType}) = holds_tracked_pointer(eltype(type))
holds_tracked_pointer(::LLVM.LLVMType) = false

"""
    define_tracked_pointers!(mod) -> count

Make null of the undefined values that flow into a `phi` of pointers the garbage
collector tracks; returns how many there were.

A variable that is assigned on some paths only, a union's boxed part for instance, has
no value on the others, and after LLVM's optimizations that is a `phi` with `undef`
coming in. Julia's GC lowering roots the `phi` like any tracked pointer: where it is
alive across a call, its value is stored in the function's GC frame, undefined or
not, and the collector follows it. Undefined means "any value" to a backend. On a
register machine that tends to be what the register last held; a wasm local is shared
by every value the backend gave the same local, and what it last held is as likely an
address in the stack as anything. The collector then marks whatever it finds there.
Null is one of the values `undef` may take, and the one a root may hold.
"""
function define_tracked_pointers!(mod::LLVM.Module)
    count = 0
    for f in functions(mod), block in blocks(f), instruction in instructions(block)
        instruction isa LLVM.PHIInst || continue
        type = value_type(instruction)
        holds_tracked_pointer(type) || continue
        for (index, operand) in enumerate(operands(instruction))
            operand isa Union{LLVM.UndefValue,LLVM.PoisonValue} || continue
            LLVM.API.LLVMSetOperand(instruction, index - 1, LLVM.null(type))
            count += 1
        end
    end
    return count
end

has_parameter_attribute(f::LLVM.Function, index::Integer, name::String) =
    LLVM.API.LLVMGetEnumAttributeAtIndex(f, index,
        LLVM.API.LLVMGetEnumAttributeKindForName(name, length(name))) != C_NULL

"The parameter Julia passes the task's GC-stack pointer in, if `f` has one."
function swiftself_parameter(f::LLVM.Function)
    for (index, parameter) in enumerate(parameters(f))
        has_parameter_attribute(f, index, "swiftself") && return parameter
    end
    return nothing
end

"""
    lower_ptls!(mod)

Replace `julia.get_pgcstack()` — "where is the current task's GC stack?" — with wasm
code. This stands in for Julia's `LowerPTLS` pass, which emits thread-local-storage
access for the host platform (thread-pointer assembly, or a call through a getter)
and has no wasm case.

A wasm module is one thread, so the runtime's thread-local task pointer is an ordinary
global. Its address is stored at image load in the image's `jl_tls_offset` slot (the
slot that natively holds the offset from the thread pointer; the thread pointer is 0
here), and compiled code loads through it: two loads, no call.

Functions that receive the pointer as their `swiftself` argument use that, as in
Julia's pass. `julia.get_pgcstack_or_new()`, used by `@ccallable` entry points, also
initializes the runtime on first use.
"""
function lower_ptls!(mod::LLVM.Module)
    i64 = LLVM.Int64Type()
    ptr = LLVM.PointerType(LLVM.Int8Type())
    getter_type = LLVM.FunctionType(ptr)

    function tls_offset_slot()
        haskey(globals(mod), "jl_tls_offset") && return globals(mod)["jl_tls_offset"]
        slot = GlobalVariable(mod, i64, "jl_tls_offset")
        visibility!(slot, LLVM.API.LLVMHiddenVisibility)
        return slot
    end
    function load_pgcstack!(builder)
        address = load!(builder, i64, tls_offset_slot())
        return load!(builder, ptr, inttoptr!(builder, address, ptr), "pgcstack")
    end
    # `pgcstack == null ? jl_autoinit_and_adopt_thread() : pgcstack`, as its own function
    # so call sites need no control flow
    function pgcstack_or_new()
        name = "whisk.pgcstack_or_new"
        haskey(functions(mod), name) && return functions(mod)[name]
        adopt_name = "ijl_autoinit_and_adopt_thread"
        adopt = haskey(functions(mod), adopt_name) ? functions(mod)[adopt_name] :
                LLVM.Function(mod, adopt_name, getter_type)
        f = LLVM.Function(mod, name, getter_type)
        linkage!(f, LLVM.API.LLVMInternalLinkage)
        entry = BasicBlock(f, "entry")
        slow = BasicBlock(f, "adopt")
        done = BasicBlock(f, "done")
        @dispose builder = IRBuilder() begin
            position!(builder, entry)
            current = load_pgcstack!(builder)
            br!(builder, icmp!(builder, LLVM.API.LLVMIntEQ, current, LLVM.null(ptr)), slow, done)
            position!(builder, slow)
            adopted = call!(builder, getter_type, adopt)
            br!(builder, done)
            position!(builder, done)
            result = phi!(builder, ptr)
            append!(LLVM.incoming(result), [(current, entry), (adopted, slow)])
            ret!(builder, result)
        end
        return f
    end

    for (intrinsic, or_new) in (("julia.get_pgcstack", false), ("julia.get_pgcstack_or_new", true))
        haskey(functions(mod), intrinsic) || continue
        getter = functions(mod)[intrinsic]
        for use in collect(uses(getter))
            call = user(use)::LLVM.CallInst
            caller = LLVM.parent(LLVM.parent(call))
            argument = swiftself_parameter(caller)
            replacement = if argument !== nothing
                argument
            else
                @dispose builder = IRBuilder() begin
                    position!(builder, call)
                    or_new ? call!(builder, getter_type, pgcstack_or_new()) : load_pgcstack!(builder)
                end
            end
            replace_uses!(call, replacement)
            erase!(call)
        end
        erase!(getter)
    end
    return mod
end

"""
    ImageSymbols(prefix, loader_symbols)

How the symbols of one image are named in the module it is linked into.

Every image, the system image and each package image, names its tables and entry
points the same. Natively each is a shared library with a symbol table of its own;
linked statically they share one namespace, so the symbols of each image get a
`prefix`. With `loader_symbols` that includes the four symbols the runtime finds an
image by ([`IMAGE_LOADER_SYMBOLS`](@ref)): true for package images, which the runtime
looks up through a table of images. The system image keeps those names, because the
runtime refers to it directly.
"""
struct ImageSymbols
    prefix::String
    loader_symbols::Bool
end

"The names of the system image."
ImageSymbols() = ImageSymbols("jlimage.", false)

"""
The symbols Julia's loader asks an image's library for (staticdata.c, `get_image_buf`;
from Julia 1.13 on also `jl_image_unpack_uncomp`), in the order of the fields of
`whisk_image_t` (substrate/src/whisk_dl.c).
"""
const IMAGE_LOADER_SYMBOLS = VERSION < v"1.13-" ?
    ("get_jl_RTLD_DEFAULT_handle_addr", "jl_system_image_size", "jl_system_image_data", "jl_image_pointers") :
    ("get_jl_RTLD_DEFAULT_handle_addr", "jl_system_image_size", "jl_system_image_data", "jl_image_pointers",
     "jl_system_image_checksum", "jl_image_unpack")

"""
    privatize_image_symbols!(mod, image)

Give the symbols of the image `mod` belongs to their image-specific names
([`ImageSymbols`](@ref)).

Julia marks the symbols an image uses only internally (its tables, its copy of
`jl_small_typeof`, the `jl_tls_offset` slot, functions shared between code shards) as
hidden: natively they are private to the image's shared library. Linking statically
puts them into one namespace with the runtime, which defines some of the same names
for its own copies, and with the other images. Renaming them consistently across all
of an image's modules keeps them apart.
"""
function privatize_image_symbols!(mod::LLVM.Module, image::ImageSymbols)
    for value in Iterators.flatten((collect(globals(mod)), collect(functions(mod))))
        symbol = name(value)
        visibility(value) == LLVM.API.LLVMHiddenVisibility ||
            (image.loader_symbols && symbol in IMAGE_LOADER_SYMBOLS) || continue
        name!(value, image.prefix * symbol)
    end
    return mod
end

"""
    widen_invoke_wrappers!(mod) -> count

Route the image's `jfptr_*` wrappers through four-argument thunks in the function
tables.

The runtime calls a method's `invoke` pointer as `(f, args, nargs, codeinstance)`.
Julia's ahead-of-time wrappers take three arguments and ignore the fourth, which
native calling conventions allow. A wasm indirect call checks the callee's exact type,
so each wrapper referenced from a function table (`jl_fvar_ptrs*`, from which the
runtime fills `invoke`) is replaced there by a thunk of the four-argument type that
tail-calls it.
"""
function widen_invoke_wrappers!(mod::LLVM.Module)
    ptr = LLVM.PointerType(LLVM.Int8Type())
    count = 0
    for table in collect(globals(mod))
        startswith(name(table), "jl_fvar_ptrs") || continue
        LLVM.isdeclaration(table) && continue
        entries = collect(operands(initializer(table)))
        changed = false
        for (index, entry) in enumerate(entries)
            entry isa LLVM.Function && startswith(name(entry), "jfptr_") || continue
            entries[index] = invoke_thunk!(mod, entry, ptr)
            changed = true
            count += 1
        end
        changed && initializer!(table, ConstantArray(ptr, convert(Vector{LLVM.Constant}, entries)))
    end
    return count
end

function invoke_thunk!(mod::LLVM.Module, wrapper::LLVM.Function, ptr::LLVM.LLVMType)
    wrapper_type = function_type(wrapper)
    wrapper_parameters = collect(parameters(wrapper_type))
    thunk_type = LLVM.FunctionType(return_type(wrapper_type), vcat(wrapper_parameters, LLVM.LLVMType[ptr]))
    thunk = LLVM.Function(mod, name(wrapper) * ".invoke", thunk_type)
    linkage!(thunk, LLVM.API.LLVMInternalLinkage)
    @dispose builder = IRBuilder() begin
        position!(builder, BasicBlock(thunk, "entry"))
        arguments = collect(parameters(thunk))[1:length(wrapper_parameters)]
        result = call!(builder, wrapper_type, wrapper, arguments)
        LLVM.tailcall!(result, true)
        ret!(builder, result)
    end
    return thunk
end
