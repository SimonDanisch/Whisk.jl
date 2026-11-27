# A Bonito app that runs in the browser, without a server: the Julia side of the app
# is in a WebAssembly module, and the page talks to it by messages.
#
# Bonito sends its messages over a `FrontendConnection`. Natively that is a websocket
# to the Julia process; here it is the message channel between the module and its
# host (WhiskHost).

using Bonito
include(joinpath(@__DIR__, "..", "..", "src", "host", "WhiskHost.jl"))

"The connection of a session whose frontend is the page hosting this module."
mutable struct WhiskConnection <: Bonito.FrontendConnection
    open::Bool
end
WhiskConnection() = WhiskConnection(true)

Base.isopen(connection::WhiskConnection) = connection.open
Base.close(connection::WhiskConnection) = (connection.open = false; nothing)

# The program posts two kinds of messages, told apart by their first byte: the page
# to show (`P`), once, and then Bonito's own binary messages (`B`).
const PAGE, BONITO = UInt8('P'), UInt8('B')

function Base.write(::WhiskConnection, bytes::AbstractVector{UInt8})
    WhiskHost.post(UInt8[BONITO; bytes])
    return nothing
end

# The JavaScript half: `window.whisk` is provided by the hosting page (index.html).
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

function demo_app()
    return App() do
        slider = Bonito.Slider(1:100)
        squares = map(value -> "$(value)² = $(value^2), computed by Julia in this page", slider.value)
        button = Bonito.Button("count")
        clicks = Observable(0)
        on(_ -> clicks[] += 1, button.value)
        DOM.div(
            DOM.h2("A Bonito app without a server"),
            slider, DOM.p(squares),
            button, DOM.p(map(count -> "clicked $count times", clicks)))
    end
end

# Render the app, hand the page to the host, then pass the frontend's messages to the
# session for as long as the page lives.
Base.@ccallable function bonito_serve()::Cint
    # no compression: zlib is not part of the wasm runtime
    session = Session(WhiskConnection(); asset_server = Bonito.NoServer(), compression_enabled = false)
    page = sprint(io -> Bonito.page_html(io, session, demo_app()))
    WhiskHost.post(UInt8[PAGE; codeunits(page)])
    for message in WhiskHost.messages()
        put!(Bonito.inbox(session), message)
    end
    return 0
end
