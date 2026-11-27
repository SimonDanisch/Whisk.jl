# The smallest notebook cell: evaluate Julia source text and return what a REPL would
# print. Needs an untrimmed image (`trim = :no`), which carries the parser, lowering and
# everything else a new piece of code may call.

"The text of the last result, NUL-terminated; kept alive here while the host reads it."
const OUTPUT = Ref(UInt8[0x00])

Base.@ccallable function whisk_eval(code::Ptr{UInt8}, length::Int64)::Ptr{UInt8}
    source = unsafe_string(code, length)
    text = try
        value = include_string(Main, source, "cell")
        value === nothing ? "" : sprint(show, MIME"text/plain"(), value)
    catch err
        # the error is the cell's output
        "ERROR: " * sprint(showerror, err)
    end
    OUTPUT[] = push!(Vector{UInt8}(text), 0x00)
    return pointer(OUTPUT[])
end
