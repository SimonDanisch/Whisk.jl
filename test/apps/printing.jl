const PARTS = Any["uniform ", "vec2", " size;"]

printed(io::IO) = (println(io, PARTS[1], PARTS[2], PARTS[3]); position(io))
const PRINTED_WHILE_LOADING = printed(IOBuffer())

Base.@ccallable printed_length()::Int64 = printed(IOBuffer())
