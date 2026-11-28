# Turn LAPACK's bitcode (build-deps.sh) into the archive liblapack.a.
#
# Run from a Julia session that has Whisk loaded:
#
#     include("substrate/unify-lapack.jl")
#
# The C translation of LAPACK declares the routines it calls inconsistently between
# files, which the wasm linker does not accept. `Whisk.unify_calls` makes every call
# agree with the routine's definition (in LAPACK itself, or in the BLAS and the libc
# it is linked with) and compiles the modules to wasm objects.

using Whisk

"The variables of toolchain.env (`export NAME=\"value\"` lines)."
function toolchain(file::AbstractString)
    variables = Dict{String,String}()
    for line in eachline(file)
        matched = match(r"^export (\w+)=\"(.*)\"$", line)
        matched === nothing || (variables[matched[1]] = matched[2])
    end
    return variables
end

"`work` is the build directory of the running Julia's release (`work/<release>`, see env.sh)."
function unify_lapack(work::AbstractString = joinpath(@__DIR__, "work", string(VersionNumber(VERSION.major, VERSION.minor, VERSION.patch))))
    tools = toolchain(joinpath(work, "toolchain.env"))
    library_dir = joinpath(work, "sysroot", "lib", "wasm64-wasip1")
    bitcode_dir = joinpath(work, "deps-src", "lapack-bc")
    object_dir = joinpath(work, "deps-src", "lapack-obj")
    # what LAPACK calls outside of itself: the BLAS, the libc and the compiler's
    # helpers, all of which the linker searches before liblapack.a
    known = Dict{String,Union{Nothing,Whisk.WasmSignature}}()
    for archive in ("libblis.a", "libc.a", "libclang_rt.builtins.a"), (_, member) in Whisk.read_archive(joinpath(library_dir, archive))
        Whisk.is_wasm_object(member) || continue
        merge!(known, Whisk.object_symbols(member).defined)
    end
    bitcode = [first(splitext(name)) => read(joinpath(bitcode_dir, name)) for name in readdir(bitcode_dir) if endswith(name, ".bc")]
    objects, unresolved = Whisk.unify_calls(bitcode, known)
    rm(object_dir; force = true, recursive = true)
    mkpath(object_dir)
    for (name, bytes) in objects
        write(joinpath(object_dir, name * ".o"), bytes)
    end
    archive = joinpath(library_dir, "liblapack.a")
    rm(archive; force = true)
    ar = joinpath(tools["WHISK_LLVM_TOOLS"], "llvm-ar")
    library_path = tools["WHISK_TOOL_LIBPATH"] * ":" * joinpath(tools["WHISK_LLVM_TOOLS"], "..", "lib")
    run(addenv(`$ar rcs $archive $(readdir(object_dir; join = true))`, "LD_LIBRARY_PATH" => library_path))
    return (; archive, objects = length(objects), unresolved)
end

unify_lapack()
