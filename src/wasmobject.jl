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

"The type indices of the functions a module imports, in index order."
function read_function_imports(io::IO)
    type_indices = Int[]
    for _ in 1:read_leb(io)
        read_name(io)                       # module
        read_name(io)                       # field
        kind = read(io, UInt8)
        if kind == 0x00                     # function
            push!(type_indices, read_leb(io))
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
    return type_indices
end

const SYMBOL_FUNCTION, SYMBOL_DATA, SYMBOL_SECTION = 0x00, 0x01, 0x03
const SYMBOL_LOCAL, SYMBOL_UNDEFINED, SYMBOL_EXPLICIT_NAME = 0x02, 0x10, 0x40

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
    defined_symbols(object) -> Dict{String,Union{Nothing,WasmSignature}}

The symbols a wasm object file defines for other objects to link against: functions
with their signature, data symbols with `nothing`.
"""
function defined_symbols(object::Vector{UInt8})
    is_wasm_object(object) || throw(ArgumentError("not a WebAssembly object file"))
    io = IOBuffer(object)
    skip(io, 8)                             # magic, version
    types = WasmSignature[]
    imported = Int[]                        # type index of each imported function
    defined = Int[]                         # type index of each defined function
    symbols = Dict{String,Union{Nothing,WasmSignature}}()
    while !eof(io)
        id = read(io, UInt8)
        section = IOBuffer(read(io, read_leb(io)))
        if id == 0x01
            types = read_types(section)
        elseif id == 0x02
            imported = read_function_imports(section)
        elseif id == 0x03
            defined = Int[read_leb(section) for _ in 1:read_leb(section)]
        elseif id == 0x00 && read_name(section) == "linking"
            each_symbol(section) do kind, flags, index, name
                flags & (SYMBOL_UNDEFINED | SYMBOL_LOCAL) == 0 || return
                if kind == SYMBOL_FUNCTION
                    symbols[name] = types[defined[index - length(imported) + 1] + 1]
                elseif kind == SYMBOL_DATA
                    symbols[name] = nothing
                end
            end
        end
    end
    return symbols
end
