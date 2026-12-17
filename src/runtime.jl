"""
Variadic functions of the C library and of Julia's runtime that a `ccall` may name,
with their number of fixed parameters.

wasm passes variadic arguments in memory, through one extra pointer parameter, so a
call must agree with its callee on whether it is variadic and on where the fixed
parameters end. Native calling conventions are lenient about both, and Julia code
relies on that in a few places. A function's wasm type does not tell whether it is
variadic, so it has to be known from elsewhere: for these functions from this list,
for the libraries of a runtime from their headers (`variadic.txt` in the runtime
directory, written by substrate/build-deps.sh).
"""
const VARIADIC_C_FUNCTIONS = Dict(
    "jl_safe_printf" => 1, "ijl_safe_printf" => 1, "jl_printf" => 2, "ijl_printf" => 2,
    "ijl_errorf" => 1, "ijl_exceptionf" => 2,
    "printf" => 1, "fprintf" => 2, "sprintf" => 2, "snprintf" => 3, "sscanf" => 2,
    "open" => 2, "fcntl" => 2, "ioctl" => 2)

"""
    Runtime(version = VERSION)

The prebuilt wasm runtime for one Julia release: Julia's C runtime compiled to wasm64
(`libwhiskrt.a`), the libraries it and Julia's standard libraries call, and the index
of the symbols they define.

A system image is a memory dump of runtime data structures, so the runtime must come
from exactly the Julia version that built the image. The directory is produced by
`substrate/build64.sh`, and Whisk downloads it prebuilt ([`runtime_directory`](@ref)).
It holds nothing of the machine that built it, but it speaks the numbers of that
machine's operating system: Base has the host's `open` flags and error codes baked in.
"""
struct Runtime
    version::VersionNumber
    dir::String
    "what a `ccall` can reach: a function's wasm signature, or `nothing` for a data symbol"
    symbols::Dict{String,Union{Nothing,WasmSignature}}
    "the variadic functions among them, with their number of fixed parameters"
    variadic::Dict{String,Int}
end

function Runtime(version::VersionNumber = VERSION)
    release = VersionNumber(version.major, version.minor, version.patch)
    return Runtime(release, runtime_directory(release))
end

function Runtime(release::VersionNumber, dir::AbstractString)
    symbols = Dict{String,Union{Nothing,WasmSignature}}()
    for line in eachline(symbol_index(dir))
        name, signature = split(line, ' ')
        symbols[name] = signature == "data" ? nothing : parse(WasmSignature, signature)
    end
    variadic = copy(VARIADIC_C_FUNCTIONS)
    listing = joinpath(dir, "variadic.txt")
    if isfile(listing)
        for line in eachline(listing)
            name, fixed_parameters = split(line, ' ')
            variadic[name] = parse(Int, fixed_parameters)
        end
    end
    return Runtime(release, dir, symbols, variadic)
end

"The name of the runtime for the Julia release `release` in `Artifacts.toml`."
artifact_name(release::VersionNumber) = "runtime-$release"

"The name of the compiler for the Julia release `release` in `Artifacts.toml`."
compiler_artifact_name(release::VersionNumber) = "compiler-$release"

"""
    compiler_object(runtime) -> path

Julia's code generator and LLVM for wasm64 as one object: what a module that compiles
at run time is linked with in addition to the runtime (`link` with `compiler`). It is
the one built in this checkout if the runtime is (`substrate/build-llvm.sh` writes
`substrate/dist/<release>/compiler/compiler.o`), else the prebuilt one that
`Artifacts.toml` names for the release, which is downloaded when it is first needed.
A compiler is built against the LLVM of its Julia release, and not every release that
has a runtime has one.
"""
function compiler_object(runtime::Runtime)
    has_compiler(runtime) || error("""
        Whisk has no compiler for the runtime in $(runtime.dir) (Julia $(runtime.version)):
        a module of it runs code it was not built with in Julia's interpreter (leave out
        `compiler`). substrate/build-llvm.sh builds the compiler for a runtime.""")
    bundled = joinpath(runtime.dir, "compiler", "compiler.o")
    isfile(bundled) && return bundled
    return joinpath(@artifact_str(compiler_artifact_name(runtime.version)), "compiler.o")
end

"""
The symbols of a compiler that code in a module finds by name: LLVM's C interface,
Julia's own JIT, and the symbols LLVM.jl uses to identify the LLVM version and ABI.
"""
const LLVM_DISABLE_ABI_CHECKS = "_ZN4llvm24DisableABIBreakingChecksE"

is_compiler_interface(name::AbstractString) =
    occursin(r"^(LLVM|JLJIT)[A-Z]", name) || name == "_ZN4llvm16LTOCodeGenerator16getVersionStringEv" ||
    name == LLVM_DISABLE_ABI_CHECKS

"The compiler symbols found by name, with their signatures or `nothing` for data."
function compiler_interface(object::AbstractString)
    defined = object_symbols(read(object)).defined
    return Dict(name => signature for (name, signature) in defined
                if is_compiler_interface(name) && (signature !== nothing || name == LLVM_DISABLE_ABI_CHECKS))
end

"""
    index_compiler(object) -> path

Write one line per compiler interface symbol. Data symbols use `data` as their type.
"""
function index_compiler(object::AbstractString)
    symbols = compiler_interface(object)
    index = symbol_index(dirname(object))
    open(index, "w") do io
        for name in sort!(collect(keys(symbols)))
            println(io, name, ' ', something(symbols[name], "data"))
        end
    end
    return index
end

"""
    compiler_symbols(runtime) -> Dict{String,Union{Nothing,WasmSignature}}

What a module with the compiler of `runtime` has to offer by name in addition to the
runtime ([`compiler_interface`](@ref)): LLVM.jl in such a module looks its functions up
like that, as it does natively in the library of LLVM. The compiler's index says what
there is; a compiler that was packaged before it had one is read itself.
"""
function compiler_symbols(runtime::Runtime)
    object = compiler_object(runtime)
    index = symbol_index(dirname(object))
    is_built_here(runtime) && !(isfile(index) && mtime(index) >= mtime(object)) && index_compiler(object)
    isfile(index) || return compiler_interface(object)
    symbols = Dict{String,Union{Nothing,WasmSignature}}()
    for line in eachline(index)
        name, signature = split(line, ' ')
        symbols[name] = signature == "data" ? nothing : parse(WasmSignature, signature)
    end
    # Older published indexes contain functions only. LLVMExtra_jll needs the
    # ABI marker to choose the correct wrapper for a compiler without assertions.
    if !haskey(symbols, LLVM_DISABLE_ABI_CHECKS)
        defined = object_symbols(read(object)).defined
        haskey(defined, LLVM_DISABLE_ABI_CHECKS) && (symbols[LLVM_DISABLE_ABI_CHECKS] = nothing)
    end
    return symbols
end

"Whether `runtime` is one built in this checkout (`substrate/dist/<release>`), not a downloaded one."
is_built_here(runtime::Runtime) = runtime.dir == joinpath(pkgdir(Whisk), "substrate", "dist", string(runtime.version))

"""
    has_compiler(runtime = Runtime()) -> Bool

Whether there is a compiler for `runtime` ([`compiler_object`](@ref)), so that modules
of it can be built with `compiler = true`.
"""
function has_compiler(runtime::Runtime = Runtime())
    isfile(joinpath(runtime.dir, "compiler", "compiler.o")) && return true
    is_built_here(runtime) && return isfile(joinpath(runtime.dir, "compiler", "compiler.o"))
    return compiler_artifact_name(runtime.version) in keys(TOML.parsefile(joinpath(pkgdir(Whisk), "Artifacts.toml")))
end

"""
    runtime_directory(release) -> directory

Where the wasm runtime for the Julia release `release` is: the one built in this
checkout if there is one (`substrate/build64.sh` writes `substrate/dist/<release>`),
else the prebuilt one that `Artifacts.toml` names, which is downloaded the first time
it is needed.
"""
function runtime_directory(release::VersionNumber)
    built = joinpath(pkgdir(Whisk), "substrate", "dist", string(release))
    if isdir(built)
        # a runtime under construction: its index follows its archives
        index = symbol_index(built)
        isfile(index) && mtime(index) >= maximum(mtime, archives(built)) || index_runtime(built)
        return built
    end
    return prebuilt_runtime(release)
end

"""
    prebuilt_runtime(release) -> directory

The prebuilt runtime for the Julia release `release`, which `Artifacts.toml` names:
downloaded the first time, and kept with Julia's other artifacts.
"""
function prebuilt_runtime(release::VersionNumber)
    Sys.islinux() && Sys.ARCH === :x86_64 || @warn("""
        Whisk is being ported to $(Sys.MACHINE): modules build, but an image carries numbers
        of the system it was compiled on (the flags of `open`, error codes, Win32 calls),
        and the prebuilt runtime speaks those of Linux x86-64 so far.""", maxlog = 1)
    name = artifact_name(release)
    prebuilt = keys(TOML.parsefile(joinpath(pkgdir(Whisk), "Artifacts.toml")))
    if !(name in prebuilt)
        releases = join(sort!([chopprefix(entry, "runtime-") for entry in prebuilt]), ", ")
        error("""
            Whisk has no wasm runtime for Julia $release. It has one for Julia $releases.
            A system image only runs on the runtime of the Julia release that wrote it:
            use one of those releases (`juliaup add <release>`), or build the runtime
            for this one, see substrate/ in the Whisk repository.""")
    end
    return @artifact_str(name)
end

symbol_index(dir::AbstractString) = joinpath(dir, "symbols.txt")

"""
What decides how the `ccall`s of an image are bound, as one number: the symbols of the
runtime with their types, and which of them are variadic. Objects compiled against
one runtime are not reused with another.
"""
binding_inputs(runtime::Runtime) = hash((read(symbol_index(runtime.dir)), sort!(collect(runtime.variadic))))

"""
What decides how a module of an image is compiled to a wasm object, as one number: how
its `ccall`s are bound ([`binding_inputs`](@ref)) and Whisk's own part of the
compilation, the passes of `retarget`. Objects that one state of them compiled are not
reused with another: a pass that was fixed has to reach every object.
"""
compilation_inputs(runtime::Runtime) =
    hash((binding_inputs(runtime), (read(joinpath(@__DIR__, file)) for file in ("retarget.jl", "passes.jl", "ccall.jl", "float16.jl"))...))

"The archives of a runtime directory in link order: the runtime itself, then the libraries."
function archives(dir::AbstractString)
    runtime = joinpath(dir, "libwhiskrt.a")
    libraries = filter(path -> endswith(path, ".a") && path != runtime, readdir(dir; join = true))
    return [runtime; libraries]
end

"""
Function and data symbols the linker defines itself (wasm-ld, `WasmSym` in its
`Symbols.h`), which an object may therefore reference without anyone defining them.
"""
const LINKER_SYMBOLS = ("__wasm_call_ctors", "__wasm_call_dtors", "__wasm_apply_data_relocs",
    "__wasm_apply_global_relocs", "__wasm_init_memory", "__wasm_init_tls", "__dso_handle",
    "__data_end", "__global_base", "__heap_base", "__heap_end", "__stack_low", "__stack_high",
    "__memory_base", "__table_base", "__tls_base", "__tls_size", "__tls_align")

"""
    index_runtime(dir) -> path

Write the symbol index of the runtime directory `dir`: one line `name signature` per
symbol its archives define, with `data` in place of the signature for data symbols.
Only symbols that can actually be linked are listed:

* Where two archive members define a name, the first in link order counts, as for the
  linker. If both definitions are strong, the later member cannot be linked at all
  (taking it for another of its symbols would define the name twice), so nothing it
  defines is listed: Julia's `rtutils.c` and the libc both define the stack
  protector's symbols, for instance.
* A member of a library that needs a symbol nobody defines cannot be linked either:
  the libc's `main` wrapper without a `main`, or its complex `pow` without the
  compiler builtin for complex multiplication. The runtime itself (the first archive)
  is exempt: it is always linked whole, and what it needs beyond the libraries is the
  image.
"""
function index_runtime(dir::AbstractString)
    runtime, libraries... = archives(dir)
    claimed = Set{String}()                 # names an earlier member defines strongly
    members = @NamedTuple{defined::Dict{String,Union{Nothing,WasmSignature}}, undefined::Vector{String}, required::Bool}[]
    # the interface of Julia's code generator is part of the runtime in every module:
    # its stand-in (`nocompiler.o`) or the code generator itself, which defines the same
    stand_in = ["nocompiler.o" => read(joinpath(dir, "nocompiler.o"))]
    for (archive, contents) in ((runtime, stand_in), ((archive, read_archive(archive)) for archive in (runtime, libraries...))...)
        for (_, member) in contents
            is_wasm_object(member) || continue
            defined, weak, undefined = object_symbols(member)
            # (a function of the stand-in that is no part of the interface kept its
            # `_fallback` name, which only the stand-in has)
            contents === stand_in && filter!(((name, _),) -> !endswith(name, "_fallback"), defined)
            strong = setdiff(keys(defined), weak)
            any(in(claimed), strong) && continue
            union!(claimed, strong)
            push!(members, (; defined, undefined, required = archive == runtime))
        end
    end
    while true
        available = union!(Set{String}(LINKER_SYMBOLS), (keys(member.defined) for member in members)...)
        linkable = filter(member -> member.required || all(in(available), member.undefined), members)
        length(linkable) == length(members) && break
        members = linkable
    end
    # the first definition in link order counts
    symbols = Dict{String,Union{Nothing,WasmSignature}}()
    for member in members, (name, signature) in member.defined
        get!(symbols, name, signature)
    end
    index = symbol_index(dir)
    open(index, "w") do io
        for name in sort!(collect(keys(symbols)))
            println(io, name, ' ', something(symbols[name], "data"))
        end
    end
    return index
end

"""
What a module links: the startup object, the runtime (taken whole, like the shared
library it is natively; the linker still drops unreachable functions), the libraries
searched for what those and the program's `ccall`s need, and `interpreter`, the object
that makes the runtime run code without a compiled version (for images that keep
their methods' source). Such code is interpreted in a module with `nocompiler`, the
stand-in for Julia's code generator, and compiled in one with the code generator
itself ([`compiler_object`](@ref)).
"""
function link_inputs(rt::Runtime)
    runtime, libraries... = archives(rt.dir)
    return (startfile = joinpath(rt.dir, "crt1-reactor.o"), runtime, libraries = collect(libraries),
            interpreter = joinpath(rt.dir, "interpreter.o"), nocompiler = joinpath(rt.dir, "nocompiler.o"))
end
