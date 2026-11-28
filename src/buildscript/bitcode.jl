# Bitcode for every package that is precompiled on this image.
#
# An untrimmed image is also linked into a native system image, and the packages a
# module should contain are precompiled against it by stock Julia: `using Makie` in a
# Julia process running on that image. Precompilation writes a cache file and a native
# package image. Whisk needs the package image as LLVM bitcode as well, from the same
# compile (two compiles of a package do not lay out its data the same way, and
# dependent packages refer into it by offset).
#
# The compile happens in a child process whose command line `Base.create_expr_cache`
# puts together, with no way to add to it from outside. So the image carries a method
# of that function which adds `--output-unopt-bc` and then calls the original.
# It is switched on by the environment variable WHISK_BITCODE_DIR, the directory
# to write `<package>-<uuid>.bc.a` to; without it the image precompiles like any other.

module WhiskBitcode

const DIRECTORY_VARIABLE = "WHISK_BITCODE_DIR"

"The bitcode archive of package `pkg` within the bitcode directory."
archive_name(pkg::Base.PkgId) = string(pkg.name, "-", something(pkg.uuid, "none"), ".bc.a")

"`flags` with the option that makes the compile of `pkg` write its bitcode, if asked for."
function with_bitcode(flags::Cmd, pkg::Base.PkgId, output_o::Union{Nothing,String})
    directory = get(ENV, DIRECTORY_VARIABLE, "")
    # only a compile that writes a native package image has code to write as bitcode
    (isempty(directory) || output_o === nothing) && return flags
    return `$flags --output-unopt-bc $(joinpath(directory, archive_name(pkg)))`
end

function patch!()
    # the world in which `create_expr_cache` still is Base's own method
    original_world = Base.get_world_counter()
    # (with the keyword arguments it has from Julia 1.13 on, which its caller passes)
    @eval Base function create_expr_cache(pkg::PkgId, input::String, output::String, output_o::Union{Nothing,String},
                                          concrete_deps::Vector{Pair{PkgId,UInt128}}, flags::Cmd, cacheflags::CacheFlags,
                                          internal_stderr::IO, internal_stdout::IO, loadable_exts::Union{Vector{PkgId},Nothing};
                                          keywords...)
        return invoke_in_world($original_world, create_expr_cache, pkg, input, output, output_o, concrete_deps,
                               $with_bitcode(flags, pkg, output_o), cacheflags, internal_stderr, internal_stdout,
                               loadable_exts; keywords...)
    end
    return nothing
end

end # module WhiskBitcode
