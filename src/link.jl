# Step 3: link the image objects with the wasm runtime.

"""
    link(objects, output, runtime; exports = String[], interpreter = false, debuginfo = false,
         stack_size = 8 << 20) -> output

Link wasm objects and the runtime into one module with Julia's bundled `lld`.

The result is a WASI "reactor": it has no `main`; the host calls `_initialize` once
and then the exported functions. `exports` names the program's `Base.@ccallable`
functions to make callable from the host.

With `interpreter`, code that has no compiled version in the image runs in Julia's
interpreter. That needs an image which kept the source of its methods (`trim = :no`);
without it, calling such code is an error.

Function names are always kept, so stack traces of the module are readable. The
DWARF line tables and type descriptions are only kept with `debuginfo`; they add
about a quarter to the size of a module.
"""
function link(objects::Vector{String}, output::AbstractString, runtime::Runtime;
              exports::AbstractVector{<:AbstractString} = String[], interpreter::Bool = false,
              debuginfo::Bool = false, stack_size::Integer = 8 << 20)
    inputs = link_inputs(runtime)
    # `ijl_init_with_image_handle` is the runtime's name for jl_init_with_image_handle
    exported = vcat(["_initialize", "ijl_init_with_image_handle"], exports)
    # A warning of the linker means a call whose type does not match its callee, which
    # traps when it runs; `bind_ccalls!` leaves none, so any is treated as an error.
    cmd = `$(LLD_jll.lld()) -flavor wasm -mwasm64 --no-entry --fatal-warnings
           -z stack-size=$stack_size
           $(debuginfo ? String[] : ["--strip-debug"])
           $(["--export=$name" for name in exported])
           $(inputs.startfile) $objects $(interpreter ? [inputs.interpreter] : String[])
           --whole-archive $(inputs.runtime) --no-whole-archive $(inputs.libraries)
           -o $output`
    # lld's diagnostics are the useful part of a failed link; `run`'s own error would
    # bury them under the command line and the environment
    diagnostics = IOBuffer()
    process = run(pipeline(ignorestatus(cmd); stdout = diagnostics, stderr = diagnostics))
    message = String(take!(diagnostics))
    success(process) || error("linking $output failed:\n$message")
    return output
end
