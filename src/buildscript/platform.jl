# What differs for code that will run on the Whisk wasm runtime rather than on the
# machine compiling it. Runs in the compiling process after juliac's build script,
# which uses the same technique (redefining methods before the image is written) to
# adapt Base for trimming.

module WhiskPlatform

"""
    GuardedInit(message, init)

A package initializer whose failure is reported instead of ending the program.

Every loaded package is part of the image, including the ones a program only depends
on indirectly, and their `__init__` functions run when the module starts. Some of
them set up a native library that does not exist in the wasm runtime (`Downloads`
initializes libcurl, for example). Natively such a failure means the package cannot
be loaded; in a wasm module the rest of the program is usually unaffected, so the
error is printed and startup goes on. Using the package afterwards fails at the
point of use.
"""
struct GuardedInit{F}
    message::String
    init::F
end

function (guarded::GuardedInit)()
    try
        guarded.init()
    catch err
        Base.showerror_nostdio(err, guarded.message)
    end
    return nothing
end

"Call `visit` on `root` and on all modules nested in it."
function each_module(visit::F, root::Module) where {F}
    visit(root)
    for name in names(root; all = true)
        Base.isdeprecated(root, name) && continue
        isdefined(root, name) || continue
        child = getglobal(root, name)
        child isa Module && child !== root && parentmodule(child) === root && each_module(visit, child)
    end
    return nothing
end

has_initializer(mod::Module) = isdefined(mod, :__init__) && Base.binding_module(mod, :__init__) === mod

is_jll(mod::Module) = endswith(String(nameof(mod)), "_jll")

"Whether this code runs in a Whisk module: the one Julia runtime without a JIT."
in_module() = ccall(:jl_get_JIT, Ref{String}, ()) == "none"

"""
    PortableInit(message, init, wanted)

A module initializer for an image that runs in two places: in a wasm module, and as a
native system image on the host, where packages are precompiled against it. On the
host it is the stock initializer `init`. In a module, `wanted` says whether it runs at
all, and a failure is reported instead of ending the program (see [`GuardedInit`](@ref)).
"""
struct PortableInit{F}
    message::String
    init::F
    wanted::Bool
end

function (portable::PortableInit)()
    in_module() || return portable.init()
    portable.wanted || return nothing
    try
        portable.init()
    catch err
        Base.showerror_nostdio(err, portable.message)
    end
    return nothing
end

"""
    adapt!(symbols_file, portable)

Adjust the loaded modules for the wasm runtime, whose linked symbols (what a `ccall`
can reach) are listed in `symbols_file`.

With `portable` the image also has to work as a native system image, so every
adjustment is made when a module starts, depending on where that is, and not while the
image is built.
"""
function adapt!(symbols_file::String, portable::Bool)
    runtime_symbols = Set{String}(String(first(split(line, ' '))) for line in eachline(symbols_file))
    # `wanted`: whether the stock initializer should run in a wasm module
    replace_init!(mod::Module, wanted::Bool) =
        if portable
            init = PortableInit("[whisk] module $mod could not be initialized", getglobal(mod, :__init__), wanted)
            Core.eval(mod, :(const __init__ = $init))
        elseif wanted
            init = GuardedInit("[whisk] module $mod could not be initialized", getglobal(mod, :__init__))
            Core.eval(mod, :(const __init__ = $init))
        else
            @eval mod __init__() = nothing
        end

    # Base configures GMP and MPFR when it starts: they get Julia's allocator and
    # exponent range. Where the wasm runtime does not link the library there is nothing
    # to configure. The initializer is dropped rather than left to fail: its stock form
    # reports the failure as a warning on every start. The library's functions
    # themselves stay as they are and raise an error naming the missing symbol if
    # called.
    for (mod, required_symbol) in ((Base.GMP, "__gmpz_init"), (Base.MPFR, "mpfr_init2"))
        required_symbol in runtime_symbols || replace_init!(mod, false)
    end

    # LinearAlgebra's initializer points libblastrampoline at a BLAS library, checks
    # the result and sets the number of BLAS threads. A wasm module has its BLAS linked
    # in, single-threaded, so none of that applies.
    linear_algebra = Base.maybe_root_module(Base.PkgId(
        Base.UUID("37e2e46d-f89d-539d-b4ee-838fcccc9c8e"), "LinearAlgebra"))
    linear_algebra === nothing || replace_init!(linear_algebra, false)

    for root in Base.loaded_modules_array()
        root in (Core, Base, Main) && continue
        if is_jll(root)
            # JLL packages exist to locate a native library on disk and open it when
            # they are loaded. A wasm module has its native code linked in (or does not
            # have it at all), so there is nothing to locate or open.
            has_initializer(root) && replace_init!(root, false)
            continue
        end
        each_module(root) do mod
            has_initializer(mod) && mod !== linear_algebra || return
            replace_init!(mod, true)
        end
    end
    return nothing
end

end # module WhiskPlatform
