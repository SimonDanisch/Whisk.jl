# Step 3: link the image objects with the wasm runtime.

"""
    link(objects, output, runtime; exports = String[], interpreter = false, compiler = false,
         images = PackageImage[], debuginfo = false, stack_size = 8 << 20,
         max_memory = nothing) -> output

Link wasm objects and the runtime into one module with Julia's bundled `lld`.

The result is a WASI "reactor": it has no `main`; the host calls `_initialize` once
and then the exported functions. `exports` names the program's `Base.@ccallable`
functions to make callable from the host.

With `interpreter`, code that has no compiled version in the image runs in Julia's
interpreter. That needs an image which kept the source of its methods (`trim = :no`);
without it, calling such code is an error. Such a module can make any foreign call:
it keeps every function of the runtime and its libraries, findable by name (see
[`symbol_table`](@ref)), and exports its function table so that the host can add the
call trampolines the interpreter asks for.

With `compiler` as well, such code is compiled instead, as natively: the module
contains Julia's code generator and LLVM. What they compile is loaded as further wasm
modules that share this one's memory, function table and stack pointer, which is why
the stack pointer is exported too, and the tag of the exception `longjmp` is made of.

`images` are the package images whose objects are among `objects`; the module gets a
table of them, through which Julia's loader finds each one ([`image_table`](@ref)).

Function names are always kept, so stack traces of the module are readable. The
DWARF line tables and type descriptions are only kept with `debuginfo`; they add
about a quarter to the size of a module.

Set `max_memory` in bytes (a multiple of 64 KiB) to specify a maximum for the module's
linear memory. A maximum lets a host expose the memory as a resizable ArrayBuffer.
"""
function link(objects::Vector{String}, output::AbstractString, runtime::Runtime;
              exports::AbstractVector{<:AbstractString} = String[], interpreter::Bool = false, lookup::Union{Nothing,Regex} = nothing,
              compiler::Bool = false, images::AbstractVector{<:AbstractPackageImage} = PackageImage[], debuginfo::Bool = false,
              stack_size::Integer = 8 << 20, max_memory::Union{Nothing,Integer} = nothing)
    compiler && !interpreter &&
        throw(ArgumentError("a module that compiles at run time is one that runs code it was not built with: `compiler` needs `interpreter`"))
    max_memory === nothing || (max_memory > 0 && iszero(max_memory % 65536)) ||
        throw(ArgumentError("max_memory must be a positive multiple of 65536 bytes"))
    inputs = link_inputs(runtime)
    open_world = String[]
    generated = mktempdir()
    if interpreter
        symbols = joinpath(generated, "symbols.o")
        write(symbols, symbol_table(runtime; compiler))
        open_world = [inputs.interpreter, symbols, "--export-table", "--growable-table"]
    end
    if !interpreter && lookup !== nothing
        # `ccall`s through a lazy library (JLLs, from Julia 1.13 on) are looked up by name when they run
        symbols = joinpath(generated, "symbols.o")
        write(symbols, symbol_table(runtime; only = lookup))
        push!(open_world, symbols)
    end
    if compiler
        append!(open_world, [compiler_object(runtime), "--export=__stack_pointer", "--export=__c_longjmp"])
    else
        push!(open_world, inputs.nocompiler)
    end
    if !isempty(images)
        table = joinpath(generated, "images.o")
        write(table, image_table(images))
        push!(open_world, table)
    end
    linked_images = String[link_image_object(image, dirname(output)) for image in images if image isa WasmPackageImage]
    # `ijl_init_with_image_handle` is the runtime's name for jl_init_with_image_handle
    exported = vcat(["_initialize", "ijl_init_with_image_handle"], exports)
    # A warning of the linker means a call whose type does not match its callee, which
    # traps when it runs; `bind_ccalls!` leaves none, so any is treated as an error.
    arguments = `-mwasm64 --no-entry --fatal-warnings
                 -z stack-size=$stack_size
                 $(max_memory === nothing ? String[] : ["--max-memory=$max_memory"])
                 $(debuginfo ? String[] : ["--strip-debug"])
                 $(["--export=$name" for name in exported])
                 $(inputs.startfile) $objects $linked_images $open_world
                 --whole-archive $(inputs.runtime) --no-whole-archive $(inputs.libraries)`.exec
    # A module that would be linked from what it was linked from stays the file it is:
    # what is made from it, a snapshot and the parts a site serves, then stays as well.
    made_from = link_stamp(arguments, generated)
    stamp = output * ".linked-from"
    isfile(output) && isfile(stamp) && read(stamp, String) == made_from && return output
    rm(stamp; force = true)
    # lld's diagnostics are the useful part of a failed link; `run`'s own error would
    # bury them under the command line and the environment
    diagnostics = IOBuffer()
    # A site can link hundreds of image paths, which exceed Windows' command-line
    # limit. Select the same response-file quoting on every host.
    response = joinpath(generated, "link.rsp")
    open(response, "w") do io
        for arg in [arguments; "-o"; output]
            println(io, '"', replace(arg, '\\' => "\\\\", '"' => "\\\""), '"')
        end
    end
    command = `$(LLD_jll.lld()) -flavor wasm --rsp-quoting=posix $("@" * response)`
    process = run(pipeline(ignorestatus(command); stdout = diagnostics, stderr = diagnostics))
    message = String(take!(diagnostics))
    success(process) || error("linking $output failed:\n$message")
    write(stamp, made_from)
    return output
end

"""
    link_image_object(image, outdir) -> object

Resolve the references between an image's shards into one relocatable object, then
give the definitions image-specific names for the link with other package images.
"""
function link_image_object(image::WasmPackageImage, outdir::AbstractString)
    directory = mkpath(joinpath(outdir, "obj", "wasm-images", string(image.id.uuid)))
    output = joinpath(directory, first(splitext(basename(image.cachefile))) * ".o")
    archive = abspath(image.archive)
    prefix = ImageSymbols(image).prefix
    stamp = output * ".linked-from"
    inputs = string(hash((LLD_jll.lld_path, archive, mtime(archive), filesize(archive), prefix, read(@__FILE__),
                          read(joinpath(@__DIR__, "wasmobject.jl")))))
    isfile(output) && isfile(stamp) && read(stamp, String) == inputs && return output
    mktempdir(directory) do scratch
        merged = joinpath(scratch, "image.o")
        command = `$(LLD_jll.lld()) -flavor wasm -mwasm64 -r --fatal-warnings --whole-archive $archive --no-whole-archive -o $merged`
        diagnostics = IOBuffer()
        process = run(pipeline(ignorestatus(command); stdout = diagnostics, stderr = diagnostics))
        success(process) || error("linking $(image.id.name) failed:\n$(String(take!(diagnostics)))")
        renamed = joinpath(scratch, "renamed.o")
        write(renamed, namespace_object(read(merged), prefix))
        mv(renamed, output; force = true)
        write(stamp, inputs)
    end
    return output
end

"""
What a link is made from, as one string: the linker and its `arguments`, and of every
file among them when it was written and how large it is. The files `link` writes itself
are in `generated`, a directory that is new each time: they count as what they hold.
"""
function link_stamp(arguments::Vector{String}, generated::AbstractString)
    described = map(arguments) do argument
        startswith(argument, generated) && return (basename(argument), hash(read(argument)))
        return isfile(argument) ? (argument, mtime(argument), filesize(argument)) : (argument,)
    end
    return string(hash((LLD_jll.lld_path, described)))
end
