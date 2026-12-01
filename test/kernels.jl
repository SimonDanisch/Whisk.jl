# Test kernels: Julia functions that are HARD TO COMPILE correctly to wasm, one per
# known-hard class (each class bit us at least once — see memory/whisk-* notes).
# Every kernel is deterministic, takes no arguments, and returns a Float64 checksum,
# so native Julia and the wasm build can be compared to 1e-10.
module WhiskTestKernels

# 1. integer arithmetic incl. div/rem/overflow-wrap (basic codegen sanity)
function k01_arith()
    s = Int64(0)
    for i in 1:97
        s = s * 3 + i
        s = s ÷ 2 + s % 7 - (s >> 3) + (s << 1) % 1009
    end
    return Float64(s % 100003)
end

# 2. Float64 special functions (libm lowering: sqrt/exp/log/sin)
function k02_float()
    s = 0.0
    for i in 1:50
        x = i / 7.0
        s += sqrt(x) - log(1 + x) + exp(-x) * sin(x)
    end
    return s
end

# 3. mapreduce chain (sum/mean/extrema — the jlsys_mapreduce class)
function k03_mapreduce()
    v = [sin(i * 0.1) * 10 for i in 1:200]
    lo, hi = extrema(v)
    return sum(v) + sum(abs2, v) / length(v) + lo * hi
end

# 4. sort with a custom `by` closure (comparison closures + Base sort machinery)
function k04_sort()
    v = [((i * 2654435761) % 1000) - 500 for i in 1:150]
    sort!(v; by = x -> abs(x - 3))
    s = 0.0
    for (i, x) in enumerate(v)
        s += i * x / 1000
    end
    return s
end

# 5. Dict + Symbol hashing (smallintset/speckeyset + hashing class)
function k05_dict()
    d = Dict{Symbol,Int}()
    ks = (:a, :b, :c, :d, :e, :f, :g, :h)
    for (i, k) in enumerate(ks), _ in 1:i
        d[k] = get(d, k, 0) + i
    end
    return Float64(sum(values(d)) + length(d))
end

# 6. String building, comparison, hashing (memhash/memcmp floor class)
function k06_string()
    parts = String[]
    for i in 1:20
        push!(parts, string("x", i, i % 3 == 0 ? "!" : "?"))
    end
    j = join(parts, "-")
    h = hash(j) % UInt64(2^40)
    return Float64(length(j) + count(==('!'), j) * 1000) + Float64(h % 977)
end

# 7. Int128/UInt128 arithmetic (the wasm_apint 128-bit class)
function k07_int128()
    a = Int128(2)^80 + 12345
    b = Int128(3)^40 - 7
    q = (a * b) ÷ (Int128(10)^12)
    r = (a + b) % Int128(99991)
    u = UInt128(a) >> 13
    return Float64(q % 100003) + Float64(r) + Float64(u % UInt128(1009))
end

# 8. higher-order function + runtime dispatch through invokelatest (reactive class)
const FNS = Any[x -> x * x + 1.0, x -> 2x - 3.0, x -> abs(x) + 0.5]
function k08_closure()
    s = 0.0
    for (i, f) in enumerate(FNS)
        s += Base.invokelatest(f, Float64(i))::Float64
    end
    return s + sum(map(x -> x^2 + s % 5, [1.0, 2.0, 3.0]))
end

# 9. kwargs + NamedTuple plumbing (kwcall/pairs/merge class)
kw_helper(x; scale = 2.0, offset = 0.0) = x * scale + offset
function k09_kwargs()
    s = kw_helper(3.0)
    s += kw_helper(4.0; scale = 0.5)
    s += kw_helper(5.0; offset = 10.0, scale = 3.0)
    nt = merge((a = 1.0, b = 2.0), (b = 20.0, c = 3.0))
    return s + nt.a + nt.b + nt.c
end

# 10. comprehension → Generator machinery (comprehensions drag Generators in)
function k10_comprehension()
    v = [i^2 + 3i for i in 1:40 if i % 3 != 0]
    m = [i * j for i in 1:6, j in 1:5]
    return Float64(sum(v)) + Float64(sum(m)) + Float64(length(v) * size(m, 2))
end

# 11. NaN/Inf handling in reductions (the extrema-NaN MWE class)
function k11_nan()
    v = [1.0, NaN, 3.0, -Inf, 5.0, Inf, -2.0]
    finite = filter(isfinite, v)
    lo, hi = extrema(finite)
    nnan = count(isnan, v)
    return lo + hi + nnan * 100 + (isnan(sum(v)) ? 7.0 : 0.0)
end

# 12. Rational + mixed-type promotion chain (promote_op/vect class)
function k12_rational()
    r = sum(1 // i for i in 1:12)
    x = Float64(r) + float(3 // 7)
    mixed = [1, 2.5, 3 // 2]                 # promotes to Float64 via vect chain
    return x + sum(mixed)
end

# 13. Float16: WebAssembly has no such type, so it is computed as Float32 and rounded.
#     Comparisons combined with other conditions are what LLVM 20's backend stumbles
#     over (src/float16.jl); subnormals and NaN are where a detour over Float32 shows.
function k13_float16()
    values = Float16[0.1, -2.5, 3.75, 6.0e-5, 1.0e-7, 65504, -0.0, Inf, NaN, 1 / 3]
    s = 0.0
    for a in values, b in values
        c = a * b + a / (abs(b) + Float16(1)) - rem(a, b == 0 ? Float16(1) : b)
        isnan(c) || isinf(c) || (s += Float64(c))
        s += (a < b) + 2 * (a == b) + 4 * (isnan(a) || b > 0)
        s += issubnormal(a) + 8 * signbit(b)
    end
    for x in values
        isfinite(x) || continue
        s += Float64(sqrt(abs(x))) + Float64(floor(x)) + Float64(round(x)) + Float64(trunc(x))
        s += reinterpret(UInt16, x) / 65536 + Float64(Float16(round(Int, clamp(x, -100, 100))))
        s += Float64(fma(x, x, Float16(0.5))) + Float64(x^3)
    end
    return s + Float64(sum(Float16.(1:50) ./ Float16(7))) + Float64(maximum(sort(filter(isfinite, values))))
end

# 14. Pointers in an address space of their own, as packages for GPUs keep them
#     (`Core.LLVMPtr{T,1}`): a wasm module has one address space, and the cast between
#     two is nothing its backend can select.
@noinline spaced(pointer::Ptr{Float64}) = reinterpret(Core.LLVMPtr{Float64,1}, pointer)
@noinline plain(pointer::Core.LLVMPtr{Float64,1}) = reinterpret(Ptr{Float64}, pointer)
function k14_addrspace()
    values = collect(1.0:8.0)
    s = 0.0
    GC.@preserve values begin
        pointer = spaced(Base.unsafe_convert(Ptr{Float64}, values))
        for index in eachindex(values)
            unsafe_store!(plain(pointer), unsafe_load(plain(pointer), index) * index, index)
            s += unsafe_load(plain(pointer), index)
        end
    end
    return s + sum(values)
end

# name => function, in suite order
const KERNELS = [
    "test_k01" => k01_arith,
    "test_k02" => k02_float,
    "test_k03" => k03_mapreduce,
    "test_k04" => k04_sort,
    "test_k05" => k05_dict,
    "test_k06" => k06_string,
    "test_k07" => k07_int128,
    "test_k08" => k08_closure,
    "test_k09" => k09_kwargs,
    "test_k10" => k10_comprehension,
    "test_k11" => k11_nan,
    "test_k12" => k12_rational,
    "test_k13" => k13_float16,
    "test_k14" => k14_addrspace,
]

end # module
