# The program of a module that runs programs it was not built with: Julia itself and
# one entry point that evaluates source text (`Whisk.kernel()`).
#
# It is the base image of a module whose own program is a package: compiled on its own
# as a package image, linked into the module, and loaded by `using` (`Whisk.build`,
# `packages`). The host starts that program by evaluating a line of Julia. Builds that
# share this file and a build directory share the base image, and with it the package
# images of everything else.

"The text of the last result, NUL-terminated; kept alive here while the host reads it."
const OUTPUT = Ref(UInt8[0x00])

Base.@ccallable function whisk_eval(code::Ptr{UInt8}, length::Int64)::Ptr{UInt8}
    source = unsafe_string(code, length)
    text = try
        value = include_string(Main, source, "page")
        value === nothing ? "" : sprint(show, MIME"text/plain"(), value)
    catch err
        # the error is what the host shows
        "ERROR: " * sprint(showerror, err, catch_backtrace())
    end
    OUTPUT[] = push!(Vector{UInt8}(text), 0x00)
    return pointer(OUTPUT[])
end
