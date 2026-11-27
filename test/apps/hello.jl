# Smallest possible image: one type-stable ccallable, no allocation, no dispatch.
Base.@ccallable function whisk_add(a::Int64, b::Int64)::Int64
    return a + b
end
# A ccallable that allocates, dispatches dynamically and calls into the runtime.
Base.@ccallable function whisk_sumsq(n::Int64)::Float64
    v = Any[]
    for i in 1:n
        push!(v, isodd(i) ? i : Float64(i))
    end
    s = 0.0
    for x in v
        s += x * x
    end
    return s
end
