# What differs for code that will run on the Whisk wasm runtime rather than on the
# machine compiling it. Runs in the compiling process after juliac's build script,
# which uses the same technique (redefining methods before the image is written) to
# adapt Base for trimming.

module WhiskPlatform

has_initializer(mod::Module) = isdefined(mod, :__init__) && Base.binding_module(mod, :__init__) === mod

is_jll(mod::Module) = endswith(String(nameof(mod)), "_jll")

"Whether this code runs in a Whisk module: the one Julia runtime without a JIT."
in_module() = ccall(:jl_get_JIT, Ref{String}, ()) == "none"

"""
    HostOnlyInit(init)

A module initializer that only runs on the host.

An untrimmed image runs in two places: in a wasm module, and as a native system image
on the host, where packages are precompiled against it. Some of its modules set up
native libraries when they start, which the host needs and a module must not do.
"""
struct HostOnlyInit{F}
    init::F
end

(host_only::HostOnlyInit)() = in_module() ? nothing : host_only.init()

"""
    adapt!(symbols_file, portable)

Adjust the loaded modules for the wasm runtime, whose linked symbols (what a `ccall`
can reach) are listed in `symbols_file`: the initializers of some modules must not run
there.

With `portable` the image also has to work as a native system image, so those
initializers stay and decide when they run ([`HostOnlyInit`](@ref)).

Every other initializer runs as it is. One that fails, because it needs something a
module does not have, is reported by the runtime, and the program goes on (a `__wasm__`
branch of `jl_module_run_initializer`).
"""
function adapt!(symbols_file::String, portable::Bool)
    runtime_symbols = Set{String}(String(first(split(line, ' '))) for line in eachline(symbols_file))
    skip_init!(mod::Module) =
        if portable
            host_only = HostOnlyInit(getglobal(mod, :__init__))
            Core.eval(mod, :(const __init__ = $host_only))
        else
            @eval mod __init__() = nothing
        end

    # Base configures GMP and MPFR when it starts: they get Julia's allocator and
    # exponent range. Where the wasm runtime does not link the library there is nothing
    # to configure, and the stock initializer would report that on every start. The
    # library's functions themselves stay as they are and raise an error naming the
    # missing symbol if called.
    for (mod, required_symbol) in ((Base.GMP, "__gmpz_init"), (Base.MPFR, "mpfr_init2"))
        required_symbol in runtime_symbols || skip_init!(mod)
    end

    # LinearAlgebra's initializer points libblastrampoline at a BLAS library, checks
    # the result and sets the number of BLAS threads. A wasm module has its BLAS linked
    # in, single-threaded, so none of that applies.
    linear_algebra = Base.maybe_root_module(Base.PkgId(
        Base.UUID("37e2e46d-f89d-539d-b4ee-838fcccc9c8e"), "LinearAlgebra"))
    linear_algebra === nothing || skip_init!(linear_algebra)

    # JLL packages exist to locate a native library on disk and open it when they are
    # loaded. A wasm module has its native code linked in (or does not have it at all),
    # so there is nothing to locate or open.
    for root in Base.loaded_modules_array()
        is_jll(root) && has_initializer(root) && skip_init!(root)
    end
    return nothing
end

end # module WhiskPlatform
