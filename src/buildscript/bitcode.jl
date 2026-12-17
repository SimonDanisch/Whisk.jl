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
# to write to; without it the image precompiles like any other.
#
# Julia names a cache file when the compile is through, and keeps several of one
# package side by side: compiled against different versions of what the package
# depends on, each still good for the environment it was made in. The bitcode belongs
# to one of them and to no other, so it gets the name of its cache file
# (`<Package>/<name of the cache file>.bc.a`), in a second method the image carries, of
# `Base.compilecache`. (Kept under the package's name alone, the bitcode of the last
# compile would be linked with whichever cache file Julia goes back to.)

module WhiskBitcode

const DIRECTORY_VARIABLE = "WHISK_BITCODE_DIR"

"Where the compile of package `pkg` writes its bitcode within the bitcode directory, until its cache file has a name."
archive_name(pkg::Base.PkgId) = string(pkg.name, "-", something(pkg.uuid, "none"), ".bc.a")

"Where the bitcode that belongs to the cache file `cachefile` is kept within `directory` (as `Whisk.bitcode_archive`)."
archive_path(directory::String, cachefile::String) =
    joinpath(directory, basename(dirname(cachefile)), first(splitext(basename(cachefile))) * ".bc.a")

# What a compile has just written as bitcode gets the name of the cache file Julia made of it.
function keep_bitcode(pkg::Base.PkgId, (cachefile, _)::Tuple{String,Union{Nothing,String}})
    directory = get(ENV, DIRECTORY_VARIABLE, "")
    isempty(directory) && return nothing
    written = joinpath(directory, archive_name(pkg))
    isfile(written) || return nothing
    kept = archive_path(directory, cachefile)
    mkpath(dirname(kept))
    mv(written, kept; force = true)
    return nothing
end
# (a compile that did not get as far as a cache file)
keep_bitcode(::Base.PkgId, result) = nothing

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
    # The methods below replace Base's own only with its exact signature. The streams a
    # compile writes to are `IO` up to Julia 1.13.4 and `Base.Redirectable` from 1.13.5 on,
    # where `precompilepkgs` passes the raw end of a pipe.
    stream = fieldtype(which(Base.compilecache, Tuple{Base.PkgId, String, IO, IO, Bool}).sig, 4)
    # (with the keyword arguments it has from Julia 1.13 on, which its caller passes)
    @eval Base function create_expr_cache(pkg::PkgId, input::String, output::String, output_o::Union{Nothing,String},
                                          concrete_deps::Vector{Pair{PkgId,UInt128}}, flags::Cmd, cacheflags::CacheFlags,
                                          internal_stderr::$stream, internal_stdout::$stream, loadable_exts::Union{Vector{PkgId},Nothing};
                                          keywords...)
        return invoke_in_world($original_world, create_expr_cache, pkg, input, output, output_o, concrete_deps,
                               $with_bitcode(flags, pkg, output_o), cacheflags, internal_stderr, internal_stdout,
                               loadable_exts; keywords...)
    end
    # the world in which `create_expr_cache` is the method above and `compilecache` still Base's own
    patched_world = Base.get_world_counter()
    @eval Base function compilecache(pkg::PkgId, path::String, internal_stderr::$stream, internal_stdout::$stream,
                                     keep_loaded_modules::Bool; keywords...)
        result = invoke_in_world($patched_world, compilecache, pkg, path, internal_stderr, internal_stdout,
                                 keep_loaded_modules; keywords...)
        $keep_bitcode(pkg, result)
        return result
    end
    return nothing
end

end # module WhiskBitcode
