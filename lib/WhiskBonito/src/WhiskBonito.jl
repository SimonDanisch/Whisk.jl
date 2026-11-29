"""
    WhiskBonito

Bonito apps in a Whisk module: the page that hosts the module is the app's frontend.

Bonito talks to its frontend over a connection and hands it scripts, style sheets and
fonts through an asset server. Natively those are a websocket and an HTTP server. A
module has neither: the connection is the message channel between the module and the
page (`WhiskHost`), and an asset becomes an object URL of the browser.

    using WhiskBonito
    serve_page(app)        # until the page is closed

A module cannot compile anything once it runs, so what an app is going to do should
happen once while its package is precompiled: see [`exercise`](@ref).
"""
module WhiskBonito

using Bonito
import MsgPack
import WhiskHost
using PrecompileTools: @compile_workload

export serve_page, exercise

"The connection of a session whose frontend is the page hosting this module."
mutable struct WhiskConnection <: Bonito.FrontendConnection
    open::Bool
end
WhiskConnection() = WhiskConnection(true)

Base.isopen(connection::WhiskConnection) = connection.open
Base.close(connection::WhiskConnection) = (connection.open = false; nothing)

# The program posts two kinds of messages, told apart by their first byte: the page
# to show (`P`), once, and then Bonito's own binary messages (`B`).
function Base.write(::WhiskConnection, bytes::Vector{UInt8})
    WhiskHost.post(UInt8[UInt8('B'); bytes])
    return nothing
end
Base.write(connection::WhiskConnection, bytes::AbstractVector{UInt8}) = write(connection, Vector{UInt8}(bytes))

# The JavaScript half: `window.whisk` is provided by the hosting page.
function Bonito.setup_connection(session::Session{WhiskConnection})
    return js"""
    (() => {
        const julia = window.whisk;
        julia.receive = (bytes) => Bonito.process_message(Bonito.decode_binary(bytes, $(session.compression_enabled)));
        // what arrived before this script ran
        julia.early.splice(0).forEach(julia.receive);
        // Bonito takes anything but `true` from the send function as a dead connection
        Bonito.on_connection_open((binary) => { julia.post(binary); return true; }, $(session.compression_enabled));
    })()
    """
end

"""
The assets of a session whose frontend is the page hosting this module. There is no
server to load them from, and a page cannot take megabytes of them inline, so each one
is handed to the host, which gives it a URL of the browser's (`WhiskHost.object_url`).
"""
struct WhiskAssets <: Bonito.AbstractAssetServer
    urls::Dict{String,String}       # of the assets published so far, by their key
end
WhiskAssets() = WhiskAssets(Dict{String,String}())

# sessions and their sub-sessions share the published assets
Base.similar(assets::WhiskAssets) = assets
Bonito.setup_asset_server(::WhiskAssets) = nothing

function Bonito.url(assets::WhiskAssets, asset::Bonito.AbstractAsset)
    Bonito.is_online(asset) && return Bonito.online_path(asset)
    return get!(assets.urls, Bonito.unique_file_key(asset)) do
        WhiskHost.object_url(Bonito.proxy_asset_bytes(asset), Bonito.proxy_asset_mime(asset))
    end
end

"Render `app` for the hosting page and hand it the page; returns the app's session."
function open_page(app::App)
    # no compression: zlib is not part of the wasm runtime
    session = Session(WhiskConnection(); asset_server = WhiskAssets(), compression_enabled = false)
    # the page is megabytes of text: `string` hands it on in one compiled call
    page = sprint(io -> Bonito.page_html(io, session, app))
    WhiskHost.post(string('P', page))
    return session
end

"Pass the frontend's `messages` to `session` until the channel is closed."
function relay(session::Session, messages::Channel{Vector{UInt8}})
    for message in messages
        put!(Bonito.inbox(session), message)
    end
    return nothing
end

"""
    serve_page(app::App)
    serve_page(loaded, app::App)

Render `app`, hand the page to the page that hosts this module, and pass the
frontend's messages to the app's session: until the page is closed.

`loaded(session)` is called, in a task of its own, when the page has loaded the app:
the place to start what the reader should find running.
"""
function serve_page(loaded, app::App)
    session = open_page(app)
    Base.errormonitor(@async begin
        Bonito.wait_for_ready(session)
        loaded(session)
    end)
    return relay(session, WhiskHost.messages())
end
serve_page(app::App) = serve_page(Returns(nothing), app)

"""
The frontend of a session that [`exercise`](@ref) serves: a page that is not there.
`frontend[observable] = value` does what the page does when a widget changes, for
example `frontend[slider.index] = 4` (a slider's page side sets its `index`).
"""
struct Frontend
    session::Session{WhiskConnection}
    messages::Channel{Vector{UInt8}}
end

"Send `message`, as Bonito's JavaScript would, to the session of `frontend`."
send(frontend::Frontend, message::Dict{String,Any}) = put!(frontend.messages, MsgPack.pack(message))

function Base.setindex!(frontend::Frontend, value, observable::Observable)
    # the root session knows every object that was sent to the page
    key = Bonito.cache_key(frontend.session, observable)
    haskey(frontend.session.session_objects, key) || error("the page does not have this observable: the session never sent it")
    send(frontend, Dict{String,Any}("msg_type" => Bonito.UpdateObservable, "id" => key, "payload" => value))
    return value
end

"""
    exercise(f = Returns(nothing), app::App)

Serve `app` the way [`serve_page`](@ref) does, to a page that is not there: render it,
answer as a loaded page would, call `f(frontend)`, and close the session.

This is for the precompile workload of a package whose app runs in a module. Call it
in a `PrecompileTools.@compile_workload` block with the app, and act in `f` as its
users will: set what the app's widgets set (`frontend[slider.index] = 4`), call the
app's own functions. `frontend.session` is the app's session.
"""
function exercise(f, app::App)
    messages = Channel{Vector{UInt8}}(Inf)
    session = open_page(app)
    frontend = Frontend(session, messages)
    relaying = @async relay(session, messages)
    try
        # what the page sends when it has loaded; the session then sends what it queued
        send(frontend, Dict{String,Any}("msg_type" => Bonito.JSDoneLoading, "exception" => "nothing", "session" => session.id))
        Bonito.wait_for_ready(session)
        f(frontend)
    finally
        close(messages)
        wait(relaying)
        close(session)
    end
    return nothing
end
exercise(app::App) = exercise(Returns(nothing), app)

@compile_workload begin
    slider = Bonito.Slider(1:10)
    clicks = Observable(0)
    app = App() do
        button = Bonito.Button("count")
        on(_ -> clicks[] += 1, button.value)
        DOM.div(DOM.h2("workload"), slider, DOM.p(map(value -> "value $(value)", slider.value)),
                button, DOM.p(map(count -> "clicked $count times", clicks)))
    end
    exercise(app) do frontend
        frontend[slider.index] = 4
        # the session handles its messages in a task of its own
        sleep(0.2)
    end
end

end # module WhiskBonito
