struct Node
    children::Vector{Node}
end

described(node::Node, ::Nothing = nothing) = described(node, Dict{Symbol, Any}(:name => 1))
function described(node::Node, previous::AbstractDict)
    result = copy(previous)
    known = Dict{String, Any}(string(child[:name]) => child for child in get(previous, :children, ()))
    result[:children] = map(node.children) do child
        described(child, get(known, "x", nothing))
    end
    return result
end

const TREE = Node([Node([Node(Node[])]), Node(Node[])])
Base.@ccallable circle_children()::Int64 = length(described(TREE)[:children]::Vector)
