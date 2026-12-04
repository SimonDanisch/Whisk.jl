# Packages as images of their own.
#
# One image holding Julia, Makie and everything else cannot be compiled on an ordinary
# machine: Julia generates the code of a whole image in one piece. Julia's own answer is
# the package image: every package is compiled separately, against the images of what
# it depends on, and loaded on `using`. Whisk uses exactly that, with stock Julia doing
# the compiling:
#
# 1. The base image (Julia itself and the program's entry points) is emitted as bitcode
#    for wasm and as native code, by one compile. The native half is linked into a
#    system image for the host ([`link_sysimage`](@ref)).
# 2. The packages are precompiled by a Julia process that runs on that system image
#    ([`precompile_packages`](@ref)): the stock mechanism, which the image makes write
#    each package image as bitcode too (buildscript/bitcode.jl).
# 3. Every package image is retargeted like the base image, and all of them are linked
#    into the module. A wasm module cannot load code, so "loading" a package image
#    there means restoring its heap from data that is already in memory.
#
# The module then loads a package the way Julia always does: `using Makie` finds the
# cache file in the (in-memory) depot and restores the package image it belongs to.

"""
    link_sysimage(objects, output) -> output

Link the native object files of an image ([`native_objects`](@ref)) into the system
image `output` for the host, with the linker that ships with Julia (the one it links
package images with).
"""
function link_sysimage(objects::AbstractString, output::AbstractString)
    Base.Linking.link_image(objects, output)
    return output
end

abstract type AbstractPackageImage end

"A package image whose object files already belong to a portable bootstrap."
struct BootstrapPackageImage <: AbstractPackageImage
    library::String
end

library(image::BootstrapPackageImage) = image.library

"""
    PackageImage(id, cachefile, bitcode)

A package image for the module: package `id` as stock Julia precompiled it against the
base image. `cachefile` is its cache file (`.ji`) in the build's depot, with the native
package image next to it; `bitcode` is the same package image as an archive of LLVM
bitcode.
"""
struct PackageImage <: AbstractPackageImage
    id::Base.PkgId
    cachefile::String
    bitcode::String
end

"A package image written by Julia running inside a Whisk module."
struct WasmPackageImage <: AbstractPackageImage
    id::Base.PkgId
    cachefile::String
    archive::String
end

"""
The end of the path Julia opens the image's library under: `<Package>/<name>.so`. The
runtime finds a linked image by it (`jl_dlopen` in substrate/src/whisk_dl.c).
"""
library(image::PackageImage) =
    string(basename(dirname(image.cachefile)), '/', first(splitext(basename(image.cachefile))), '.', Libc.Libdl.dlext)

library(image::WasmPackageImage) =
    string(basename(dirname(image.cachefile)), '/', first(splitext(basename(image.cachefile))), ".so")

"The names of the image's symbols in the module."
ImageSymbols(image::AbstractPackageImage) =
    ImageSymbols(string("jlimage.", replace(first(splitext(library(image))), '/' => '.'), '.'), true)

"""
    build_depots(depot) -> Vector{String}

The depots of the process that precompiles packages: `depot` for what it writes, then
the depots of the running Julia, with the ones that belong to the Julia installation
before the user's.

A cache file names the source files it was compiled from relative to the first depot
they are in, and the module finds them again in its own depot of the same kind. The
order matters where the installation itself lies inside the user's depot, as it does
with juliaup (`~/.julia/juliaup/...`): the standard library must count as part of the
installation.
"""
function build_depots(depot::AbstractString)
    installation = abspath(Sys.BINDIR, "..")
    bundled = filter(path -> startswith(path, installation), DEPOT_PATH)
    return String[depot; bundled; setdiff(DEPOT_PATH, bundled)]
end

"The depot that the packages of a build in `outdir` are precompiled into: their cache files, and what they write while they are precompiled."
build_depot(outdir::AbstractString) = joinpath(outdir, "depot")

"""
    precompile_packages(packages, sysimage, outdir; project = Base.active_project(), jobs = 4) -> images

Precompile `packages` and what they depend on against the native system image
`sysimage` of a base image, and return their [`PackageImage`](@ref)s in the order
Julia loads them.

Julia does this itself, in a process on that system image; see
`buildscript/precompile.jl`. The cache files go to `outdir/depot`, a depot in front of
the usual ones, and the bitcode to `outdir/bitcode`. Both are kept: a package that has
not changed is not compiled again. Up to `jobs` packages are compiled at the same time
(the largest ones take a few GB each), fewer on a machine that is short of memory.

Julia keeps several cache files of a package, each for the versions of its dependencies
it was compiled against, and goes back to an older one when the environment does. The
bitcode of each is kept under the name of its cache file ([`bitcode_archive`](@ref)).
"""
function precompile_packages(packages::AbstractVector{<:AbstractString}, sysimage::AbstractString,
                             outdir::AbstractString; project::Union{Nothing,AbstractString} = Base.active_project(),
                             jobs::Integer = 4)
    depot = mkpath(build_depot(outdir))
    bitcode = mkpath(joinpath(outdir, "bitcode"))
    drop_images_without_bitcode(depot, bitcode)
    listing = joinpath(outdir, "package-images.tsv")
    rm(listing; force = true)
    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    cmd = `$julia --startup-file=no --history-file=no --sysimage=$sysimage`
    project === nothing || (cmd = `$cmd --project=$project`)
    cmd = `$cmd $(joinpath(@__DIR__, "buildscript", "precompile.jl")) $listing $packages`
    # each package is precompiled by a process of its own, of up to 4 GB for the largest
    # (Makie): as many side by side as the machine has memory for
    processes = clamp(available_memory() ÷ (5 * 2^30), 1, jobs)
    cmd = addenv(cmd, "JULIA_DEPOT_PATH" => join(build_depots(depot), Sys.iswindows() ? ';' : ':'),
                 "WHISK_BITCODE_DIR" => bitcode, "JULIA_NUM_PRECOMPILE_TASKS" => string(processes))
    success(run(ignorestatus(cmd))) && isfile(listing) ||
        error("the packages $(join(packages, ", ")) could not be precompiled against the base image (Julia's messages are above)")
    images = PackageImage[]
    for line in eachline(listing)
        name, uuid, cachefile = split(line, '\t')
        id = Base.PkgId(Base.UUID(uuid), String(name))
        archive = bitcode_archive(bitcode, cachefile)
        isfile(archive) || error("""
            $name was loaded from $cachefile, which was not compiled by this build:
            there is no bitcode for it in $bitcode.""")
        push!(images, PackageImage(id, String(cachefile), archive))
    end
    return images
end

"""
    bitcode_archive(bitcode, cachefile) -> path

Where the bitcode of the package image with the cache file `cachefile` is, within the
directory `bitcode`: the compile that wrote the cache file put it there
(buildscript/bitcode.jl, `archive_path`).
"""
bitcode_archive(bitcode::AbstractString, cachefile::AbstractString) =
    joinpath(bitcode, basename(dirname(cachefile)), first(splitext(basename(cachefile))) * ".bc.a")

"""
    drop_images_without_bitcode(depot, bitcode)

Remove the package images of the build's `depot` that have no bitcode in `bitcode`,
and bitcode that belongs to no cache file. A package image is of use to a build only
with its bitcode; without it (it was compiled by a Whisk that kept bitcode by package
name, or its compile was interrupted) Julia would still load it, and the build would
have nothing to link for it. Removed, it is compiled again.
"""
function drop_images_without_bitcode(depot::AbstractString, bitcode::AbstractString)
    compiled = joinpath(depot, "compiled", "v$(VERSION.major).$(VERSION.minor)")
    isdir(compiled) || return nothing
    for package in readdir(compiled; join = true), cachefile in filter(endswith(".ji"), readdir(package; join = true))
        library = first(splitext(cachefile)) * "." * Libc.Libdl.dlext
        isfile(library) && !isfile(bitcode_archive(bitcode, cachefile)) && rm.((cachefile, library))
    end
    # what a compile wrote and no cache file took: of an interrupted compile, or of an earlier Whisk
    foreach(rm, filter(isfile, readdir(bitcode; join = true)))
    # and the bitcode of cache files that Julia has replaced or removed since
    for package in filter(isdir, readdir(bitcode; join = true)), archive in readdir(package; join = true)
        cachefile = joinpath(compiled, basename(package), replace(basename(archive), r"\.bc\.a$" => ".ji"))
        isfile(cachefile) || rm(archive)
    end
    return nothing
end

"""
    retarget(image::PackageImage, objdir, runtime, target = WasmTarget(); optlevel = 3, jobs = Threads.nthreads()) -> objects

Compile a package image to wasm objects in `objdir` and return their paths. The
objects are kept: an image whose bitcode has not changed since is not compiled again.
"""
function retarget(image::PackageImage, objdir::AbstractString, runtime::Runtime, target::WasmTarget = WasmTarget();
                  optlevel::Integer = 3, jobs::Integer = Threads.nthreads())
    directory = mkpath(joinpath(objdir, replace(first(splitext(library(image))), '/' => '.')))
    # what the objects were compiled from
    stamp = joinpath(directory, "compiled-from")
    source = string(image.bitcode, '\n', mtime(image.bitcode), '\n', compilation_inputs(runtime), '\n', optlevel)
    members = read_archive(image.bitcode)
    objects = String[joinpath(directory, replace(member, r"\.bc$" => "", '#' => '_') * ".o") for (member, _) in members]
    isfile(stamp) && read(stamp, String) == source && all(isfile, objects) && return objects
    rm(stamp; force = true)
    bindings = CcallBindings(last.(members), runtime)
    names = ImageSymbols(image)
    side_by_side(collect(zip(members, objects)); jobs) do ((_, bitcode), object)
        write(object, retarget(bitcode, bindings, runtime, target; optlevel, image = names))
    end
    close(bindings.notes)
    report_ccall_notes(bindings)
    write(stamp, source)
    return objects
end

"""
    image_table(images, target = WasmTarget()) -> Vector{UInt8}

A wasm object defining `whisk_images`, the runtime's table of the package images
linked into the module (substrate/src/whisk_dl.c), and `whisk_image_count`: for each
image the end of its library's path and the addresses of the four symbols Julia's
loader asks a package image for.
"""
function image_table(images::AbstractVector{<:AbstractPackageImage}, target::WasmTarget = WasmTarget())
    @dispose ctx = Context() begin
        tm = machine(target)
        mod = LLVM.Module("whisk_images")
        mod.triple = target.triple
        mod.datalayout = LLVM.DataLayout(tm)
        pointer = LLVM.PointerType(LLVM.Int8Type())
        entries = LLVM.Constant[]
        for image in images
            text = ConstantDataArray(LLVM.Int8Type(), UInt8[codeunits(library(image)); 0x00])
            name = GlobalVariable(mod, text.value_type, "")
            name.initializer = text
            name.constant = true
            name.linkage = LLVM.Linkage.Private
            prefix = ImageSymbols(image).prefix
            fields = LLVM.Constant[name]
            for symbol in IMAGE_LOADER_SYMBOLS
                # the first is a function (it returns an address), the others are data
                push!(fields, symbol == first(IMAGE_LOADER_SYMBOLS) ?
                    LLVM.Function(mod, prefix * symbol, LLVM.FunctionType(pointer)) :
                    GlobalVariable(mod, LLVM.Int8Type(), prefix * symbol))
            end
            push!(entries, ConstantStruct(fields))
        end
        table = ConstantArray(first(entries).value_type, entries)
        symbols = GlobalVariable(mod, table.value_type, "whisk_images")
        symbols.initializer = table
        symbols.constant = true
        count = GlobalVariable(mod, LLVM.Int64Type(), "whisk_image_count")
        count.initializer = ConstantInt(LLVM.Int64Type(), length(entries))
        count.constant = true
        return convert(Vector{UInt8}, LLVM.emit(tm, mod, LLVM.API.LLVMObjectFile))
    end
end
