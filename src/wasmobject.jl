# Reading the symbol table of WebAssembly object files.
#
# The runtime's archives are the authority on what a `ccall` can reach and with which
# types: a wasm call must match its callee's parameter and result types exactly, where
# native calling conventions forgive an `int` declared as `long`. `ccall.jl` checks
# every bound call against the signatures read here.
#
# Format: the WebAssembly binary format and the object-file conventions of
# https://github.com/WebAssembly/tool-conventions/blob/main/Linking.md

"""
    WasmSignature(params, results)

The WebAssembly type of a function: value types (`:i32`, `:i64`, `:f32`, `:f64`,
`:v128`, `:funcref`, `:externref`) of its parameters and results.
"""
struct WasmSignature
    params::Vector{Symbol}
    results::Vector{Symbol}
end

Base.:(==)(a::WasmSignature, b::WasmSignature) = a.params == b.params && a.results == b.results
Base.hash(s::WasmSignature, h::UInt) = hash(s.results, hash(s.params, hash(:WasmSignature, h)))

Base.print(io::IO, s::WasmSignature) = print(io, '(', join(s.params, ','), ")->(", join(s.results, ','), ')')
Base.show(io::IO, s::WasmSignature) = print(io, "WasmSignature\"", s, '"')

function Base.parse(::Type{WasmSignature}, text::AbstractString)
    matched = match(r"^\(([^)]*)\)->\(([^)]*)\)$", text)
    matched === nothing && throw(ArgumentError("not a wasm signature: $(repr(text))"))
    types(list) = Symbol[Symbol(name) for name in split(list, ','; keepempty = false)]
    return WasmSignature(types(matched[1]), types(matched[2]))
end

const WASM_MAGIC = UInt8[0x00, 0x61, 0x73, 0x6d]
const WASM_VALUE_TYPES = Dict{UInt8,Symbol}(
    0x7f => :i32, 0x7e => :i64, 0x7d => :f32, 0x7c => :f64, 0x7b => :v128,
    0x70 => :funcref, 0x6f => :externref)

is_wasm_object(bytes::Vector{UInt8}) = length(bytes) >= 8 && @view(bytes[1:4]) == WASM_MAGIC

function read_leb(io::IO)
    result = UInt64(0)
    shift = 0
    while true
        byte = read(io, UInt8)
        result |= UInt64(byte & 0x7f) << shift
        byte & 0x80 == 0 && return result
        shift += 7
    end
end

read_name(io::IO) = String(read(io, read_leb(io)))
read_value_types(io::IO) = Symbol[WASM_VALUE_TYPES[read(io, UInt8)] for _ in 1:read_leb(io)]

function write_leb(io::IO, value::Integer)
    while value >= 0x80
        write(io, UInt8(value & 0x7f) | 0x80)
        value >>>= 7
    end
    write(io, UInt8(value))
    return nothing
end

function write_name(io::IO, name::AbstractString)
    write_leb(io, ncodeunits(name))
    write(io, name)
    return nothing
end

"Skip the size limits of a table or memory."
function skip_limits(io::IO)
    flags = read_leb(io)
    read_leb(io)                            # minimum
    flags & 0x01 != 0 && read_leb(io)       # maximum
    return nothing
end

function read_types(io::IO)
    types = WasmSignature[]
    for _ in 1:read_leb(io)
        form = read(io, UInt8)
        form == 0x60 || error("unsupported wasm type form 0x$(string(form, base = 16))")
        params = read_value_types(io)
        push!(types, WasmSignature(params, read_value_types(io)))
    end
    return types
end

"The functions a module imports, in index order: `(module, name, type index)`."
function read_function_imports(io::IO)
    imports = Tuple{String,String,Int}[]
    for _ in 1:read_leb(io)
        from = read_name(io)
        name = read_name(io)
        kind = read(io, UInt8)
        if kind == 0x00                     # function
            push!(imports, (from, name, read_leb(io)))
        elseif kind == 0x01                 # table
            read(io, UInt8); skip_limits(io)
        elseif kind == 0x02                 # memory
            skip_limits(io)
        elseif kind == 0x03                 # global
            read(io, UInt8); read(io, UInt8)
        elseif kind == 0x04                 # tag
            read(io, UInt8); read_leb(io)
        else
            error("unsupported wasm import kind $kind")
        end
    end
    return imports
end

const SYMBOL_FUNCTION, SYMBOL_DATA, SYMBOL_SECTION = 0x00, 0x01, 0x03
const SYMBOL_WEAK, SYMBOL_LOCAL, SYMBOL_UNDEFINED, SYMBOL_EXPLICIT_NAME = 0x01, 0x02, 0x10, 0x40

"""
Visit the symbol table of a `linking` section: `visit(kind, flags, index, name)` for
every symbol, with `index` the function index of a function symbol and `name` `nothing`
where the table stores none (an undefined symbol named by its import).
"""
function each_symbol(visit::F, io::IO) where {F}
    read_leb(io) == 2 || error("unsupported wasm linking metadata version")
    while !eof(io)
        subsection = read(io, UInt8)
        payload = IOBuffer(read(io, read_leb(io)))
        subsection == 0x08 || continue      # WASM_SYMBOL_TABLE
        for _ in 1:read_leb(payload)
            kind = read(payload, UInt8)
            flags = read_leb(payload)
            defined = flags & SYMBOL_UNDEFINED == 0
            if kind == SYMBOL_DATA
                name = read_name(payload)
                if defined
                    read_leb(payload); read_leb(payload); read_leb(payload)    # segment, offset, size
                end
                visit(kind, flags, 0, name)
            elseif kind == SYMBOL_SECTION
                read_leb(payload)
            else                            # function, global, tag, table
                index = Int(read_leb(payload))
                named = defined || flags & SYMBOL_EXPLICIT_NAME != 0
                visit(kind, flags, index, named ? read_name(payload) : nothing)
            end
        end
    end
    return nothing
end

"""
    object_symbols(object) -> (defined, weak, undefined)

The symbols of a wasm object file that matter for linking it with others.

`defined` maps what it offers to other objects to the kind of symbol: functions to
their signature, data symbols to `nothing`. `weak` names those of them that give way
to another object's definition of the same name. `undefined` lists the functions and
data it needs some other object to define: not what it imports from the host (WASI
calls), and not weak references, which may stay unresolved.
"""
function object_symbols(object::Vector{UInt8})
    is_wasm_object(object) || throw(ArgumentError("not a WebAssembly object file"))
    io = IOBuffer(object)
    skip(io, 8)                             # magic, version
    types = WasmSignature[]
    imported = Tuple{String,String,Int}[]   # the imported functions
    local_types = Int[]                     # type index of each function defined here
    defined = Dict{String,Union{Nothing,WasmSignature}}()
    weak = Set{String}()
    undefined = String[]
    while !eof(io)
        id = read(io, UInt8)
        section = IOBuffer(read(io, read_leb(io)))
        if id == 0x01
            types = read_types(section)
        elseif id == 0x02
            imported = read_function_imports(section)
        elseif id == 0x03
            local_types = Int[read_leb(section) for _ in 1:read_leb(section)]
        elseif id == 0x00 && read_name(section) == "linking"
            each_symbol(section) do kind, flags, index, name
                kind == SYMBOL_FUNCTION || kind == SYMBOL_DATA || return
                if flags & SYMBOL_UNDEFINED != 0
                    flags & SYMBOL_WEAK == 0 || return
                    if kind == SYMBOL_FUNCTION
                        from, import_name, _ = imported[index + 1]
                        # "env" is where the linker's own unresolved references go;
                        # any other module is a host import the object asked for
                        from == "env" || return
                        name = something(name, import_name)
                    end
                    push!(undefined, name)
                elseif flags & SYMBOL_LOCAL == 0
                    defined[name] = kind == SYMBOL_DATA ? nothing :
                                    types[local_types[index - length(imported) + 1] + 1]
                    flags & SYMBOL_WEAK == 0 || push!(weak, name)
                end
            end
        end
    end
    return (; defined, weak, undefined)
end

"""
    namespace_object(object, prefix)

Rename the definitions and COMDAT groups of a relocatable wasm object so several
package images can share a module. An image's shards must be linked together first.
The partial link resolves the references between them. The remaining imports refer
to the runtime and keep their names. Relocations continue to use the same symbol
and section indices.
"""
function namespace_object(object::Vector{UInt8}, prefix::AbstractString)
    is_wasm_object(object) || throw(ArgumentError("not a WebAssembly object file"))
    source, output = IOBuffer(object), IOBuffer()
    write(output, read(source, 8))
    found = false
    while !eof(source)
        kind = read(source, UInt8)
        size = Int(read_leb(source))
        first = position(source) + 1
        last = first + size - 1
        payload = @view object[first:last]
        skip(source, size)
        section = IOBuffer(payload)
        if kind == 0x00 && read_name(section) == "linking"
            payload = namespace_linking_section(section, prefix)
            found = true
        end
        write(output, kind)
        write_leb(output, length(payload))
        write(output, payload)
    end
    found || error("the WebAssembly object has no linking metadata")
    return take!(output)
end

function namespace_linking_section(section::IO, prefix::AbstractString)
    read_leb(section) == 2 || error("unsupported wasm linking metadata version")
    result = IOBuffer()
    write_name(result, "linking")
    write_leb(result, 2)
    while !eof(section)
        subsection = read(section, UInt8)
        payload = read(section, read_leb(section))
        if subsection == 0x08             # WASM_SYMBOL_TABLE
            payload = namespace_symbols(IOBuffer(payload), prefix)
        elseif subsection == 0x07         # WASM_COMDAT_INFO
            payload = namespace_comdats(IOBuffer(payload), prefix)
        end
        write(result, subsection)
        write_leb(result, length(payload))
        write(result, payload)
    end
    return take!(result)
end

function namespace_symbols(symbols::IO, prefix::AbstractString)
    result = IOBuffer()
    count = read_leb(symbols)
    write_leb(result, count)
    for _ in 1:count
        kind = read(symbols, UInt8)
        flags = read_leb(symbols)
        write(result, kind)
        write_leb(result, flags)
        defined = flags & SYMBOL_UNDEFINED == 0
        renamed = defined && flags & SYMBOL_LOCAL == 0
        if kind == SYMBOL_DATA
            name = read_name(symbols)
            write_name(result, renamed ? prefix * name : name)
            if defined
                for _ in 1:3             # segment, offset, size
                    write_leb(result, read_leb(symbols))
                end
            end
        else
            write_leb(result, read_leb(symbols))    # element or section index
            if kind != SYMBOL_SECTION && (defined || flags & SYMBOL_EXPLICIT_NAME != 0)
                name = read_name(symbols)
                # The wasm backend emits a weak tag for C's longjmp. All images must
                # raise the same tag for the runtime's handlers to catch it.
                write_name(result, renamed && name != "__c_longjmp" ? prefix * name : name)
            end
        end
    end
    return take!(result)
end

function namespace_comdats(comdats::IO, prefix::AbstractString)
    result = IOBuffer()
    count = read_leb(comdats)
    write_leb(result, count)
    for _ in 1:count
        write_name(result, prefix * read_name(comdats))
        write_leb(result, read_leb(comdats))         # flags
        entries = read_leb(comdats)
        write_leb(result, entries)
        for _ in 1:entries
            write(result, read(comdats, UInt8))     # kind
            write_leb(result, read_leb(comdats))    # index
        end
    end
    return take!(result)
end
