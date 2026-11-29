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

"""
    publish(file, directory; part_size = 20 * 2^20, level = 6) -> list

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
"""
function publish(file::AbstractString, directory::AbstractString; part_size::Integer = 20 * 2^20,
                 level::Integer = 6)
    part_size > 0 || throw(ArgumentError("part_size must be positive, got $part_size"))
    mkpath(directory)
    name = basename(file)
    # the parts of an earlier, larger version would stay behind otherwise
    for existing in readdir(directory)
        startswith(existing, name * ".gz.") && rm(joinpath(directory, existing))
    end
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
    list = joinpath(directory, name * ".parts.json")
    write(list, """
        {
          "compression": "gzip",
          "size": $(filesize(file)),
          "parts": [
            $entries
          ]
        }
        """)
    return list
end
