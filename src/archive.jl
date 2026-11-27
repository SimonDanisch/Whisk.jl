# Reading `ar` archives: Julia writes its bitcode output (`--output-unopt-bc`) as one
# archive holding a module per code shard plus the image tables and data. Parsing the
# format here keeps the build free of external tools (no `ar` on Windows).

"""
    read_archive(path) -> Vector{Pair{String,Vector{UInt8}}}

Members of an `ar` archive in file order, as `name => contents`. Handles the GNU
long-name table LLVM uses for member names over 15 characters; symbol-table members
are skipped.
"""
function read_archive(path::AbstractString)
    data = read(path)
    magic = b"!<arch>\n"
    length(data) >= length(magic) && view(data, 1:length(magic)) == magic ||
        error("$path is not an ar archive")
    members = Pair{String,Vector{UInt8}}[]
    longnames = UInt8[]
    pos = length(magic) + 1
    while pos + 59 <= length(data)
        header = view(data, pos:pos+59)
        view(header, 59:60) == b"`\n" || error("$path: corrupt member header at byte $pos")
        rawname = rstrip(String(header[1:16]))
        size = parse(Int, strip(String(header[49:58])))
        body = pos + 60
        contents = data[body:body+size-1]
        if rawname == "//"
            longnames = contents
        elseif rawname != "/" && rawname != "/SYM64/"
            push!(members, member_name(rawname, longnames) => contents)
        end
        pos = body + size + isodd(size)     # members are padded to even offsets
    end
    return members
end

# "name/" is an inline name; "/<offset>" points into the long-name table, where each
# name ends in "/\n"
function member_name(rawname::AbstractString, longnames::Vector{UInt8})
    if startswith(rawname, "/")
        start = parse(Int, rawname[2:end]) + 1
        stop = findnext(==(UInt8('\n')), longnames, start)
        name = String(longnames[start:something(stop, length(longnames) + 1)-1])
        return String(rstrip(name, '/'))
    end
    return String(rstrip(rawname, '/'))
end
