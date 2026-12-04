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

"A signed LEB128 number, as the constant of an `i64.const`."
function read_signed_leb(io::IO)
    result = Int64(0)
    shift = 0
    while true
        byte = read(io, UInt8)
        result |= Int64(byte & 0x7f) << shift
        shift += 7
        byte & 0x80 == 0 && return shift < 64 && byte & 0x40 != 0 ? result | (Int64(-1) << shift) : result
    end
end

"""
The data segments in the body `section` of a module's data section, as `address =>
range of the section's bytes`. They are active segments of the one memory, each at a
constant address: what a linked module has.
"""
function data_segments(section::AbstractVector{UInt8})
    io = IOBuffer(section)
    segments = Pair{Int,UnitRange{Int}}[]
    for _ in 1:read_leb(io)
        flags = read_leb(io)
        flags == 0 || flags == 2 || error("the module has a data segment that is not put into its memory when it starts")
        flags == 2 && read_leb(io)          # the memory's index
        constant = read(io, UInt8)
        constant == 0x42 || constant == 0x41 || error("the module has a data segment at an address that is no constant")
        address = read_signed_leb(io)
        read(io, UInt8) == 0x0b || error("the module has a data segment at an address that is no constant")
        size = Int(read_leb(io))
        push!(segments, Int(address) => position(io)+1:position(io)+size)
        skip(io, size)
    end
    return segments
end

"""
    separate_data(wasm, code, data) -> (code, data)

Write the module `wasm` as two files: `code`, the module without its data segments, and
`data`, what the segments hold, as the bytes of the module's memory from address 0 to
the end of the last segment.

A module with many packages is mostly data: the package images. Engines take a module
of up to a gigabyte (V8), which such a module exceeds with its data and not without.
The host puts the data into the memory before it starts the module (`data` of
`instantiate` in js/whisk.mjs), as the engine does with the segments.
"""
function separate_data(wasm::AbstractString, code::AbstractString, data::AbstractString)
    bytes = read(wasm)
    is_wasm_object(bytes) || throw(ArgumentError("$wasm is not a WebAssembly module"))
    io = IOBuffer(bytes)
    skip(io, 8)                             # magic, version
    segments = Pair{Int,SubArray{UInt8,1,Vector{UInt8},Tuple{UnitRange{Int}},true}}[]
    open(code, "w") do out
        write(out, @view bytes[1:8])
        while !eof(io)
            start = position(io)
            id = read(io, UInt8)
            size = Int(read_leb(io))
            body = position(io)+1:position(io)+size
            skip(io, size)
            if id == 0x0b || id == 0x0c     # the data, and the number of its segments: none
                id == 0x0b && append!(segments, (address => @view(bytes[first(body)-1 .+ range]) for (address, range) in data_segments(@view bytes[body])))
                write(out, id, 0x01, 0x00)
            else
                write(out, @view bytes[start+1:last(body)])
            end
        end
    end
    memory = zeros(UInt8, maximum(((address, held),) -> address + length(held), segments; init = 0))
    for (address, held) in segments
        copyto!(memory, address + 1, held, 1, length(held))
    end
    write(data, memory)
    return (code, data)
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
    node() -> Cmd

The Node that runs modules outside a page: Electron's (`Electron_jll`), run as Node. Its
V8 has what a module needs (memory64, exceptions, SIMD and JavaScript Promise
Integration), and it comes with Whisk, whatever is installed on the machine.
"""
node() = addenv(`$(Electron_jll.electron_path)`, "ELECTRON_RUN_AS_NODE" => "1")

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
The module is run by the Node of Electron (`Electron_jll`, run as Node), whose V8 has
JavaScript Promise Integration, which the module needs; nothing has to be installed. The
files of the module's file system are expected next to it (`<name>.tar`, as `build`
writes them). The engine is given the module's data apart from it ([`separate_data`](@ref)),
so the module may be one that is too large for an engine as a whole. The snapshot is
written next to the module as `<name>.snapshot.*`, and only when the module, its files or
the program have changed.

`program` should end where nothing is going on: a snapshot cannot be taken while a
Julia task waits for something or a file is open. And it should not make what must be
new for every visitor: a program that continues from a snapshot draws the same random
numbers as any other one that does, until it calls `Random.seed!()`.
"""
function snapshot(wasm::AbstractString, program::AbstractString; entry::AbstractString = "whisk_eval")
    node = Whisk.node()
    files = first(splitext(wasm)) * ".tar"
    prefix = first(splitext(wasm)) * ".snapshot"
    started = Snapshot(prefix * ".wasm", prefix * ".memory", prefix * ".tar", prefix * ".made.json")
    scripts = [joinpath(pkgdir(Whisk), "js", name) for name in ("snapshot.mjs", "whisk.mjs")]
    inputs = string(hash((mtime(wasm), mtime(files), program, entry, read.(scripts, String)...)))
    stamp = prefix * ".made-from"
    outputs = (started.wasm, started.memory, started.files, started.made)
    isfile(stamp) && read(stamp, String) == inputs && all(isfile, outputs) && return started
    rm(stamp; force = true)
    # node gets the module without its data, which may be more than it takes in a module
    code, data = separate_data(wasm, prefix * ".code.wasm", prefix * ".data")
    made = success(run(ignorestatus(`$node $(first(scripts)) $code $files $entry $program $prefix $data`)))
    rm(code)
    rm(data)
    made || error("the snapshot of $wasm could not be made (the messages of the module are above)")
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
