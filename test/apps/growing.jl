struct Tree
    children::Dict{Symbol, Tree}
end

@noinline function add_paths!(paths, tree, depth, path)
    isempty(tree.children) && return push!(paths, path)
    for (name, child) in tree.children
        add_paths!(paths, child, depth + 1, (path..., name))
    end
    return paths
end

chain(n) = Tree(n == 0 ? Dict{Symbol, Tree}() : Dict(:child => chain(n - 1)))
Base.@ccallable path_length(n::Int64)::Int64 = length(only(add_paths!(Tuple[], chain(n), 1, ()))::Tuple)
