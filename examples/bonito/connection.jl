# Bonito's connection to a frontend that hosts the Julia program as a WebAssembly module.
#
# Bonito sends its messages over a `FrontendConnection`. Natively that is a websocket
# to the Julia process; here it is the message channel between the module and its
# host (WhiskHost). Needs `Bonito` and `WhiskHost` where it is included.
#
# This file may be run from source in a module (the BonitoBook example does), where it
# is interpreted. So it leaves every byte to compiled methods: an interpreted loop
# over a page of 10 MB takes a minute.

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

# The JavaScript half: `window.whisk` is provided by the hosting page (index.html).
function Bonito.setup_connection(session::Bonito.Session{WhiskConnection})
    return Bonito.js"""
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
The assets of a session whose frontend is the page hosting this module: scripts, style
sheets, fonts and images, which the page loads by URL. There is no server to load them
from, and a page cannot take megabytes of them inline, so each one is handed to the
host, which gives it a URL of the browser's (`WhiskHost.object_url`).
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

"""
    serve_page(app::Bonito.App)

Render `app`, hand the page to the host, then pass the frontend's messages to the
session for as long as the page lives.
"""
function serve_page(app::Bonito.App)
    # no compression: zlib is not part of the wasm runtime
    session = Bonito.Session(WhiskConnection(); asset_server = WhiskAssets(), compression_enabled = false)
    page = sprint(io -> Bonito.page_html(io, session, app))
    WhiskHost.post(string('P', page))
    for message in WhiskHost.messages()
        put!(Bonito.inbox(session), message)
    end
    return nothing
end
