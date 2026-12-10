# WhiskHost — messages between a Julia program in a Whisk module and its host.
#
# For a program that keeps running: a notebook kernel, a user interface. Such a program
# does not return to the host between events. It is started once, through
# `julia.async`, and from then on Julia's event loop runs inside that one call; the
# host and Julia talk by sending each other messages (byte vectors).
#
# This file is a package (`using WhiskHost`, for programs whose packages are linked
# into the module as package images) and can also be included as it is, which is the
# way for a trimmed program:
#
#     include(".../lib/WhiskHost/src/WhiskHost.jl")
#     Base.@ccallable function serve()::Cint
#         for message in WhiskHost.messages()       # waits for the host
#             WhiskHost.post(reply_to(message))
#         end
#         return 0
#     end
#
#     const julia = await instantiate(wasm, { onmessage: (bytes) => ... });
#     julia.async.serve();                          // not awaited: it runs until the page closes
#     julia.post(bytes);
#
# What the page is to load itself (a script, a style sheet, an image) is not sent as a
# message: `object_url(bytes, mime)` publishes the bytes and returns their URL.
#
# The same code runs in ordinary Julia, where the "host" is whoever calls `deliver` and
# reads `posted()`. That is what a warm-up run and tests use.

module WhiskHost

"Messages from the host that no one has taken yet."
const INBOX = Channel{Vector{UInt8}}(Inf)
"In ordinary Julia: what the program posted to its (absent) host."
const OUTBOX = Channel{Vector{UInt8}}(Inf)
"The task that moves messages from the runtime's queue into `INBOX`, once started."
const LISTENER = Ref{Task}()
"In ordinary Julia: what the program published with `object_url`, as `(bytes, mime)`."
const PUBLISHED = Tuple{Vector{UInt8},String}[]

"Whether this is a Whisk module: the one Julia runtime without a JIT."
in_module() = ccall(:jl_get_JIT, Ref{String}, ()) == "none"

"Move the messages the host delivers from the runtime's queue into `INBOX`, forever."
function listen()
    condition = Base.AsyncCondition()
    ccall(:whisk_message_listen, Cvoid, (Ptr{Cvoid},), condition.handle)
    try
        while true
            wait(condition)
            while true
                length = Ref{Csize_t}(0)
                data = ccall(:whisk_message_take, Ptr{UInt8}, (Ref{Csize_t},), length)
                data == C_NULL && break
                message = copy(unsafe_wrap(Array, data, length[]))
                ccall(:whisk_message_free, Cvoid, (Ptr{UInt8},), data)
                put!(INBOX, message)
            end
        end
    catch err
        # nobody waits for this task, so its failure would go unseen
        Base.showerror_nostdio(err, "WhiskHost: the task that receives the host's messages failed")
        rethrow()
    end
end

# The listener only runs in a module, so a warm-up run in ordinary Julia never reaches
# it. A trimmed image keeps what is reachable from its entry points; this makes the
# listener one. A package image has it compiled, else every page would interpret it.
Base.Experimental.entrypoint(listen, ())
precompile(listen, ())

"""
    messages() -> Channel{Vector{UInt8}}

The messages the host sends, in order. Taking from the channel waits for the next one;
while it waits, other Julia tasks and timers run.
"""
function messages()
    if in_module() && !isassigned(LISTENER)
        # the function itself is the task's code: a closure around it would be a
        # further method for a trimmed image to know about
        LISTENER[] = schedule(Task(listen))
    end
    return INBOX
end

"""
    post(message)

Send the bytes of `message` (an array of plain numbers, or a string) to the host: they
arrive as a `Uint8Array` at the `onmessage` function given to the loader. The host
copies them before `post` returns.
"""
function post(message::Union{Array,String})
    if in_module()
        GC.@preserve message ccall(:whisk_message_post, Cvoid, (Ptr{UInt8}, Csize_t), Ptr{UInt8}(pointer(message)), sizeof(message))
    else
        put!(OUTBOX, bytes(message))
    end
    return nothing
end

bytes(message::String) = Vector{UInt8}(message)
bytes(message::Array) = Vector{UInt8}(reinterpret(UInt8, vec(message)))

"""
    object_url(bytes, mime) -> String

Publish `bytes` with the media type `mime` (`"text/javascript"`, `"font/ttf"`, ...) and
return the URL under which the page that hosts the module can load them: as a script,
a style sheet, an image, or with `fetch`. It is an object URL of the browser, valid
for as long as the module lives.

In ordinary Julia `published()` has the bytes, and the URL is the path
`/whisk-object/<number in published()>`: whoever plays the host and has a real page
serves them there; without one nothing loads them.
"""
function object_url(bytes::Vector{UInt8}, mime::String)
    if !in_module()
        push!(PUBLISHED, (bytes, mime))
        return "/whisk-object/$(length(PUBLISHED))"
    end
    url = Vector{UInt8}(undef, 2048)
    written = GC.@preserve bytes mime url ccall(:whisk_object_url, Csize_t,
        (Ptr{UInt8}, Csize_t, Ptr{UInt8}, Csize_t, Ptr{UInt8}, Csize_t),
        pointer(bytes), sizeof(bytes), pointer(mime), sizeof(mime), pointer(url), sizeof(url))
    written <= sizeof(url) || error("the host published the bytes under a URL of $written bytes, which is more than WhiskHost reads")
    return String(resize!(url, written))
end

"In ordinary Julia: what the program published with `object_url`, as `(bytes, mime)` in order."
published() = PUBLISHED

"In ordinary Julia: act as the host and send `message` to the program."
deliver(message::Union{Vector{UInt8},String}) = (put!(INBOX, Vector{UInt8}(message)); nothing)

"In ordinary Julia: the messages the program posted, as a channel."
posted() = OUTBOX

"""
    JSFunction(name)

The JavaScript function `name` that the page gave the module (the option `functions` of
the loader's `instantiate`), to be called like a Julia function: `f(args...)` passes each
number as a JavaScript number and each string as two, the address and the length of its
UTF-8 bytes, which the function reads with `this.text(address, length)`; a vector likewise
as its address and length (`this.array(Int32Array, address, length)`). It returns the
function's result as a `Float64`. Nothing is copied or serialized on the way, and the
call returns when the function has.

Only a module on the page's own thread reaches the page's document this way; one in a
worker gets the worker's functions. In ordinary Julia there is no page: a `JSFunction` does
nothing and returns 0, so that code written for the page runs natively as well (the
workload of a build, which compiles that code into the module).
"""
struct JSFunction
    index::Int32
end

function JSFunction(name::String)
    in_module() || return JSFunction(Int32(-1))
    index = GC.@preserve name ccall(:whisk_js_function, Int32, (Ptr{UInt8}, Csize_t), pointer(name), sizeof(name))
    index >= 0 || error("the page gave the module no JavaScript function `$name`")
    return JSFunction(index)
end

"The numbers the arguments of a `JSFunction` call are passed as, in order: a vector as its
address and its length, which the function views with `this.array(Int32Array, address, length)`."
js_numbers(x::Real) = (Float64(x),)
js_numbers(x::String) = (Float64(UInt(pointer(x))), Float64(sizeof(x)))
js_numbers(x::DenseVector) = (Float64(UInt(pointer(x))), Float64(length(x)))
js_numbers(x, y, rest...) = (js_numbers(x)..., js_numbers(y, rest...)...)

function (f::JSFunction)()
    f.index < 0 && return 0.0   # (ordinary Julia: no page)
    return ccall(:whisk_js_call, Float64, (Int32, Ptr{Float64}, Csize_t), f.index, C_NULL, 0)
end

function (f::JSFunction)(args::Union{Real,String,DenseVector}...)
    f.index < 0 && return 0.0   # (ordinary Julia: no page)
    numbers = Ref(js_numbers(args...))
    return GC.@preserve args numbers ccall(:whisk_js_call, Float64, (Int32, Ptr{Float64}, Csize_t),
                                           f.index, numbers, length(numbers[]))
end

"""
    compile_recorded(loaded, file) -> (compiled, unreadable)

Compile the methods of the `precompile(Tuple{...})` statements in `file`, which
`Whisk.observe_compilation` recorded when a program ran natively, into the image of the
package that is being precompiled: how many it compiled, and the statements whose
signature could not be turned back into a type (it names something that is not a global
of a package, or a value that does not print as valid Julia).

A module cannot compile anything once it runs (unless it was built with Julia's compiler
in it), so what a program is going to do is compiled into a package image of the module:
the package that serves a page calls this at its top level.

The types in a signature are named from their top-level module down
(`GeometryBasics.Point{2, Float32}`), whether or not the package imports that module.
They are looked up in `loaded`, an empty module of the package itself (while a package
is precompiled, Julia evaluates nothing into other modules), which gets every loaded
module under its name.

Without the file nothing is compiled, which changes how fast the page is and nothing
else.
"""
function compile_recorded(loaded::Module, file::AbstractString)
    isfile(file) || return 0, String[]
    include_dependency(file)
    for mod in Base.loaded_modules_array()
        isdefined(loaded, nameof(mod)) || Core.eval(loaded, :(const $(nameof(mod)) = $mod))
    end
    compiled = 0
    unreadable = String[]
    for line in eachline(file)
        statement = Meta.parse(line; raise = false)
        Meta.isexpr(statement, :call, 2) && statement.args[1] === :precompile || continue
        signature = try
            Core.eval(loaded, statement.args[2])
        catch err
            err isa Exception || rethrow()
            push!(unreadable, line)
            continue
        end
        signature isa DataType && signature <: Tuple && !Base.has_free_typevars(signature) || continue
        compiled += precompile(signature)
    end
    @info "$(nameof(parentmodule(loaded))): compiled $compiled recorded methods; $(length(unreadable)) recorded signatures could not be read back"
    return compiled, unreadable
end

end # module WhiskHost
