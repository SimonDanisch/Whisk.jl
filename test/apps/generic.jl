const VALUES = Any[(1, 1), (2.5, 0x03), ('a', 'a')]

@noinline same(a, b) = a === b ? 1 : 2
@noinline sizes(::T, ::S) where {T, S} = sizeof(T) + 10 * sizeof(S)
@noinline keyword(a; other = nothing) = a === other ? 3 : 4

Base.@ccallable any_types(n::Int64)::Int64 = (v = VALUES[n]; same(v[1], v[2])::Int64)
Base.@ccallable type_parameters(n::Int64)::Int64 = (v = VALUES[n]; sizes(v[1], v[2])::Int64)
Base.@ccallable keywords(n::Int64)::Int64 = (v = VALUES[n]; keyword(v[1]; other = v[2])::Int64)
Base.@ccallable generated(n::Int64)::Int64 = length(ntuple(identity, Val((3, 7, 12)[n])::Val)::Tuple)

const TUPLES = Any[(1,), (), ("a", 2)]
@noinline count_or_none(x::Tuple) = length(x)
count_or_none(::Tuple{}) = -1
Base.@ccallable more_specific(n::Int64)::Int64 = count_or_none(TUPLES[n])::Int64

const KINDS = Any[:symbol, 2.5]
@noinline kind(x) = 0
for (number, type) in enumerate((Float64, Int, Char, String, Bool, Int8, Int16, Int32, UInt8, UInt16, UInt32, UInt64, Float16, Float32, Tuple, Dict, Set, Array))
    @eval kind(::$type) = $number
end
Base.@ccallable missing_method(n::Int64)::Int64 = try
    kind(KINDS[n])::Int64
catch err
    err isa Core.MissingCodeError ? -1 : -2
end
