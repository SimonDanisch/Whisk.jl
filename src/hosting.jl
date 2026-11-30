# Files for a static host.
#
# A module with package images is hundreds of megabytes, and compresses to a fifth of
# that. Static hosts limit the size of a file (100 MB in a GitHub repository, 25 MB on
# Cloudflare Pages), and few of them compress WebAssembly. So a large file is compressed
# here and cut into parts, and the loader (`parts` in js/whisk.mjs) puts it together
# again while it downloads. Each part is listed with its SHA-256, under which the
# loader keeps it in the browser: a page that is opened again downloads only the list.

using Zlib_jll: libz
using SHA: sha256

"Compress the file `source` into the gzip file `target`."
function gzip(source::AbstractString, target::AbstractString; level::Integer = 6)
    0 <= level <= 9 || throw(ArgumentError("the compression level is a number from 0 to 9, got $level"))
    file = ccall((:gzopen, libz), Ptr{Cvoid}, (Cstring, Cstring), target, "wb$level")
    file == C_NULL && error("cannot write $target")
    status = -1
    try
        buffer = Vector{UInt8}(undef, 2^20)
        open(source) do input
            while !eof(input)
                count = readbytes!(input, buffer)
                ccall((:gzwrite, libz), Cint, (Ptr{Cvoid}, Ptr{UInt8}, Cuint), file, buffer, count) == count ||
                    error("could not write to $target")
            end
        end
    finally
        status = ccall((:gzclose, libz), Cint, (Ptr{Cvoid},), file)
    end
    status == 0 || error("could not finish $target")
    return target
end

"Compress `bytes` in the format of zlib, which a browser reads as `deflate`."
function deflate(bytes::Vector{UInt8}; level::Integer = 6)
    compressed = Vector{UInt8}(undef, ccall((:compressBound, libz), Culong, (Culong,), length(bytes)))
    used = Ref{Culong}(length(compressed))
    status = ccall((:compress2, libz), Cint, (Ptr{UInt8}, Ref{Culong}, Ptr{UInt8}, Culong, Cint),
                   compressed, used, bytes, length(bytes), level)
    status == 0 || error("zlib could not compress $(length(bytes)) bytes (status $status)")
    return resize!(compressed, used[])
end

"""
    publish(file, directory; part_size = 20 * 2^20, level = 6, apart = false) -> list

Write `file` into `directory` in the form a static host can serve: compressed with
gzip (at `level`) and cut into parts of at most `part_size` bytes, named
`<name>.gz.000`, `<name>.gz.001`, and so on. Returns the path of `<name>.parts.json`,
which lists them with their sizes and SHA-256 hashes. The loader takes that list
wherever it takes a URL:

```js
import { JuliaWorker, parts } from './whisk.mjs';
new JuliaWorker(parts('kernel.wasm.parts.json'), { files: parts('kernel.tar.parts.json') });
```

The default `part_size` fits the hosts with the smallest limits. Parts are downloaded
side by side, so more of them cost nothing.

In a browser the loader keeps every part it has downloaded (Cache Storage), under its
hash, and checks what it downloads against the list. A page that is opened again
fetches the list and reads from there what has not changed since, whatever the host's
caching headers say.

With `apart` every part is a piece of the file that was compressed on its own
(`<name>.zz.000`, ...), and the list says where it belongs. Such parts can be
decompressed side by side and in any order, which is what the loader does with the
memory of a snapshot: for a file that is wanted as a whole and at once, it is several
times faster than one stream. They compress a little less well.

A file that is published again as it was, in the same way, is not compressed again:
the list says what it was made from (`made_from`), and nothing is written while that
still holds and the parts are there.
"""
function publish(file::AbstractString, directory::AbstractString; part_size::Integer = 20 * 2^20,
                 level::Integer = 6, apart::Bool = false)
    part_size > 0 || throw(ArgumentError("part_size must be positive, got $part_size"))
    mkpath(directory)
    name = basename(file)
    list = joinpath(directory, name * ".parts.json")
    made_from = string(hash((mtime(file), filesize(file), Int(part_size), Int(level), apart)); base = 16)
    if isfile(list) && occursin("\"made_from\": \"$made_from\"", read(list, String)) &&
       all(((part, size),) -> filesize(joinpath(directory, part)) == size, listed_parts(list))
        return list
    end
    # the parts of an earlier, larger version would stay behind otherwise
    for existing in readdir(directory)
        (startswith(existing, name * ".gz.") || startswith(existing, name * ".zz.")) && rm(joinpath(directory, existing))
    end
    apart && return publish_apart(file, directory, made_from; part_size, level)
    parts = Tuple{String,Int,String}[]
    mktemp(directory) do compressed, io
        close(io)
        gzip(file, compressed; level)
        buffer = Vector{UInt8}(undef, part_size)
        open(compressed) do input
            while !eof(input)
                count = readbytes!(input, buffer)
                part = string(name, ".gz.", lpad(length(parts), 3, '0'))
                content = view(buffer, 1:count)
                write(joinpath(directory, part), content)
                push!(parts, (part, count, bytes2hex(sha256(content))))
            end
        end
    end
    entries = join(("{\"name\": \"$(escape_string(part))\", \"size\": $size, \"hash\": \"$hash\"}"
                    for (part, size, hash) in parts), ",\n    ")
    write(list, """
        {
          "compression": "gzip",
          "size": $(filesize(file)),
          "made_from": "$made_from",
          "parts": [
            $entries
          ]
        }
        """)
    return list
end

"""
    listed_parts(list) -> [name => size, ...]

The parts that the list `list` of a published file names, with their sizes in bytes.
"""
listed_parts(list::AbstractString) =
    [String(found[1]) => parse(Int, found[2]) for found in eachmatch(r"\"name\": \"([^\"]+)\", \"size\": (\d+)", read(list, String))]

# Parts that are compressed on their own: pieces of the file, each as large as fits
# into a part once it is compressed.
function publish_apart(file::AbstractString, directory::AbstractString, made_from::AbstractString; part_size::Integer, level::Integer)
    name = basename(file)
    entries = String[]
    open(file) do input
        offset = 0
        # (what compresses to a fifth, as images do, fills a part from the first try)
        piece = 4 * part_size
        while offset < filesize(file)
            seek(input, offset)
            bytes = read(input, piece)
            compressed = deflate(bytes; level)
            if length(compressed) > part_size && length(bytes) > 1
                piece = length(bytes) ÷ 2
                continue
            end
            part = string(name, ".zz.", lpad(length(entries), 3, '0'))
            write(joinpath(directory, part), compressed)
            push!(entries, "{\"name\": \"$(escape_string(part))\", \"size\": $(length(compressed)), " *
                           "\"hash\": \"$(bytes2hex(sha256(compressed)))\", \"offset\": $offset, \"length\": $(length(bytes))}")
            offset += length(bytes)
        end
    end
    list = joinpath(directory, name * ".parts.json")
    write(list, """
        {
          "compression": "deflate",
          "apart": true,
          "size": $(filesize(file)),
          "made_from": "$made_from",
          "parts": [
            $(join(entries, ",\n    "))
          ]
        }
        """)
    return list
end

"""
    Snapshot(wasm, memory, files, made)

The files of a module that has already started ([`snapshot`](@ref)): the module
without its data, its memory, its file system as an archive, and the list of what its
host had made for it.
"""
struct Snapshot
    wasm::String
    memory::String
    files::String
    made::String
end

"""
    snapshot(wasm, program; entry = "whisk_eval") -> Snapshot

Start the module `wasm`, run the Julia code `program` in it, and write the state it is
in then, for other modules to start from: they continue where this one stopped,
without starting the runtime and without doing what `program` did.

    started = Whisk.snapshot(wasm, "using MyProgram")
    Whisk.publish(started, "site")

What a page does before it shows anything is mostly this: it loads its packages, and
loading a package image means checking every method of it against all that is loaded.
For a page with Makie that takes seconds, in every visit; from a snapshot it takes the
time of copying the memory.

`entry` is the module's function that evaluates text (the one of [`kernel`](@ref)).
The module is run by node, version 26 or newer, which has to be on the `PATH`; the
files of the module's file system are expected next to it (`<name>.tar`, as `build`
writes them). The snapshot is written next to the module as `<name>.snapshot.*`, and
only when the module, its files or the program have changed.

`program` should end where nothing is going on: a snapshot cannot be taken while a
Julia task waits for something or a file is open. And it should not make what must be
new for every visitor: a program that continues from a snapshot draws the same random
numbers as any other one that does, until it calls `Random.seed!()`.
"""
function snapshot(wasm::AbstractString, program::AbstractString; entry::AbstractString = "whisk_eval")
    node = Sys.which("node")
    node === nothing &&
        error("a snapshot is made by running the module, which takes node (26 or newer) on the PATH")
    files = first(splitext(wasm)) * ".tar"
    prefix = first(splitext(wasm)) * ".snapshot"
    started = Snapshot(prefix * ".wasm", prefix * ".memory", prefix * ".tar", prefix * ".made.json")
    scripts = [joinpath(pkgdir(Whisk), "js", name) for name in ("snapshot.mjs", "whisk.mjs")]
    inputs = string(hash((mtime(wasm), mtime(files), program, entry, read.(scripts, String)...)))
    stamp = prefix * ".made-from"
    outputs = (started.wasm, started.memory, started.files, started.made)
    isfile(stamp) && read(stamp, String) == inputs && all(isfile, outputs) && return started
    rm(stamp; force = true)
    success(run(ignorestatus(`$node $(first(scripts)) $wasm $files $entry $program $prefix`))) ||
        error("the snapshot of $wasm could not be made (the messages of the module are above)")
    write(stamp, inputs)
    return started
end

"""
    publish(started::Snapshot, directory; part_size = 20 * 2^20, level = 6) -> NamedTuple

Write the files of a snapshot into `directory` for a static host, the large ones in
parts as `publish` writes any file. Returns the names the loader is given:

```js
new JuliaWorker(parts(wasm), { files: parts(files), snapshot: { memory: parts(memory), made } });
```
"""
function publish(started::Snapshot, directory::AbstractString; options...)
    # (the memory is wanted as a whole before anything runs: its parts are decompressed side by side)
    lists = (basename(publish(started.wasm, directory; options...)),
             basename(publish(started.memory, directory; apart = true, options...)),
             basename(publish(started.files, directory; options...)))
    cp(started.made, joinpath(mkpath(directory), basename(started.made)); force = true)
    return (wasm = lists[1], memory = lists[2], files = lists[3], made = basename(started.made))
end
