"""
    Runtime(version = VERSION)

The prebuilt wasm runtime for one Julia release: Julia's C runtime compiled to wasm64
(`libwhiskrt.a`), the libraries it and Julia's standard libraries call, and the index
of the symbols they define.

A system image is a memory dump of runtime data structures, so the runtime must come
from exactly the Julia version that built the image. The directory is produced by
`substrate/build64.sh` and holds nothing host-specific.
"""
struct Runtime
    version::VersionNumber
    dir::String
    "what a `ccall` can reach: a function's wasm signature, or `nothing` for a data symbol"
    symbols::Dict{String,Union{Nothing,WasmSignature}}
end

function Runtime(version::VersionNumber = VERSION)
    release = VersionNumber(version.major, version.minor, version.patch)
    dir = joinpath(pkgdir(Whisk), "substrate", "dist", string(release))
    isdir(dir) || error("""
        Whisk has no wasm runtime for Julia $release (looked in $dir).
        A runtime is built per Julia release with `substrate/build64.sh`.""")
    index = symbol_index(dir)
    isfile(index) && mtime(index) >= maximum(mtime, archives(dir)) || index_runtime(dir)
    symbols = Dict{String,Union{Nothing,WasmSignature}}()
    for line in eachline(index)
        name, signature = split(line, ' ')
        symbols[name] = signature == "data" ? nothing : parse(WasmSignature, signature)
    end
    return Runtime(release, dir, symbols)
end

symbol_index(dir::AbstractString) = joinpath(dir, "symbols.txt")

"The archives of a runtime directory in link order: the runtime itself, then the libraries."
function archives(dir::AbstractString)
    runtime = joinpath(dir, "libwhiskrt.a")
    libraries = filter(path -> endswith(path, ".a") && path != runtime, readdir(dir; join = true))
    return [runtime; libraries]
end

"""
    index_runtime(dir) -> path

Write the symbol index of the runtime directory `dir`: one line `name signature` per
symbol its archives define, with `data` in place of the signature for data symbols.
Where two archives define a name, the first in link order counts, as for the linker.
"""
function index_runtime(dir::AbstractString)
    symbols = Dict{String,Union{Nothing,WasmSignature}}()
    for archive in archives(dir), (_, member) in read_archive(archive)
        is_wasm_object(member) || continue
        for (name, signature) in defined_symbols(member)
            get!(symbols, name, signature)
        end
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
that makes the runtime interpret code without a compiled version (for images that
keep their methods' source).
"""
function link_inputs(rt::Runtime)
    runtime, libraries... = archives(rt.dir)
    return (startfile = joinpath(rt.dir, "crt1-reactor.o"), runtime, libraries = collect(libraries),
            interpreter = joinpath(rt.dir, "interpreter.o"))
end
