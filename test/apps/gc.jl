# Exercises the garbage collector: collections on an idle heap, and under allocation
# of boxed values, arrays of references and arrays large enough to be marked in chunks.

Base.@ccallable function gc_collect()::Int64
    GC.gc()
    return 1
end

mutable struct Node
    value::Int64
    next::Union{Nothing,Node}
end

Base.@ccallable function gc_list(n::Int64)::Int64
    head = Node(0, nothing)
    for i in 1:n
        head = Node(i, head)
        i % 1000 == 0 && (head = Node(i, nothing))     # drop the list: garbage
    end
    total = 0
    node = head
    while node !== nothing
        total += node.value
        node = node.next
    end
    return total
end

Base.@ccallable function gc_strings(n::Int64)::Int64
    words = fill("x", n)
    for i in 1:n
        words[i] = string(i)
    end
    GC.gc()
    return sum(length, words)
end

Base.@ccallable function gc_arrays(rounds::Int64)::Float64
    total = 0.0
    for round in 1:rounds
        data = zeros(Float64, 4096)
        data[round % 4096 + 1] = round
        total += sum(data)
    end
    return total
end
