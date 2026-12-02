# A real page for an app that is served in ordinary Julia.
#
# In a module, the app's frontend is the page that hosts the module, and the two talk
# through `WhiskHost`. In ordinary Julia `WhiskHost` has no host: what the program posts
# waits in a channel for whoever plays one. `exercise` plays it without a page, which
# is enough for what an app computes and sends. An app that asks its page for answers,
# a WebGPU device for instance, needs a page that gives them: this is the host with
# one, a local server whose page any browser can open.

"The messages the host sends its page begin with what they are: the page to show, a message of Bonito, the number of pieces of a message of Bonito that come next, or the request to load the host's page anew."
const TO_PAGE = (page = UInt8('P'), bonito = UInt8('B'), pieces = UInt8('S'), reload = UInt8('R'))

# The page of the host before the app's page replaces it: it connects, and from then on
# is to the program what the page of a site is to its module (`boot.js`).
const HOST_PAGE = """
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>Whisk page host</title>
<script>
const socket = new WebSocket(`ws://\${location.host}/whisk-messages`);
socket.binaryType = 'arraybuffer';
// what the connection's JavaScript of the app's page talks to
window.whisk = {
  post(bytes) { socket.send(bytes); return true; },
  early: [],
  receive(bytes) { this.early.push(bytes); },
};
// a message of Bonito that comes in pieces: how many are still to come, and those that came
let pieces = { left: 0, parts: [] };
socket.onmessage = (event) => {
  const message = new Uint8Array(event.data);
  if (pieces.left > 0) {
    pieces.parts.push(message);
    if (--pieces.left === 0) window.whisk.receive(joined(pieces.parts.splice(0)));
  } else if (message[0] === $(Int(TO_PAGE.pieces))) {
    pieces.left = new DataView(message.buffer, message.byteOffset + 1, 4).getUint32(0, true);
  } else if (message[0] === $(Int(TO_PAGE.page))) {
    // the page the app rendered replaces this document; `window.whisk` stays
    document.open();
    document.write(new TextDecoder().decode(message.subarray(1)));
    document.close();
  } else if (message[0] === $(Int(TO_PAGE.reload))) {
    location.reload();
  } else {
    window.whisk.receive(message.subarray(1));
  }
};
function joined(parts) {
  const whole = new Uint8Array(parts.reduce((length, part) => length + part.length, 0));
  parts.reduce((at, part) => (whole.set(part, at), at + part.length), 0);
  return whole;
}
</script>
</head>
<body>Waiting for the app.</body>
</html>
"""

"""
    PageHost(; port = 8590)

The host of a program that runs in ordinary Julia, with a page: a server on this
machine whose page (open [`page_url`](@ref) in a browser) is to the program what the
page of a site is to its module. What the program posts arrives in that page
(`WhiskHost.post`), what the page sends arrives as the program's messages, and what the
program publishes for the page is served to it (`WhiskHost.object_url`).

    host = PageHost()
    # ... open page_url(host) in a browser ...
    exercise(interact, app, host)

serves `app` to that page the way a module does, with the same session and the same
connection, and a browser that answers. That is how an app which needs its page's
answers is operated while its module is built.

A process has one host at a time: `WhiskHost` has the one channel in each direction.
"""
mutable struct PageHost
    const server::Bonito.Server
    const changing::ReentrantLock
    "The connection of the page that is open, if one is."
    socket::Union{Nothing,Bonito.HTTP.WebSockets.WebSocket}
    "What that page sends."
    incoming::Channel{Vector{UInt8}}
    "The task that takes what the program posts to the page."
    carrying::Task
    closed::Bool

    function PageHost(; port::Integer = 8590)
        server = Bonito.Server("127.0.0.1", port)
        host = new(server, ReentrantLock(), nothing, Channel{Vector{UInt8}}(Inf))
        host.closed = false
        Bonito.route!(server, "/" => _ -> Bonito.HTTP.Response(200, ["Content-Type" => "text/html; charset=utf-8"], HOST_PAGE))
        Bonito.route!(server, r"^/whisk-object/(\d+)$" => context -> published_object(parse(Int, context.match[1])))
        Bonito.HTTPServer.websocket_route!(server, "/whisk-messages" => (_, socket) -> attend(host, socket))
        host.carrying = Base.errormonitor(@async carry(host))
        return host
    end
end

"Where the page of `host` is: what a browser has to open."
page_url(host::PageHost) = "http://127.0.0.1:$(host.server.port)/"

# (the task that carries the program's messages ends first: the next host of the
# process takes them from the same channel)
function Base.close(host::PageHost)
    host.closed = true
    wait(host.carrying)
    close(host.server)
    return nothing
end

"What the program published as number `index` (`WhiskHost.object_url`), as the answer to a request for it."
function published_object(index::Int)
    published = WhiskHost.published()
    1 <= index <= length(published) || return Bonito.HTTP.Response(404, "nothing was published under this number")
    bytes, mime = published[index]
    return Bonito.HTTP.Response(200, ["Content-Type" => mime], bytes)
end

"The connection of the page that `host` has open; waits for one, and gives `nothing` when the host is closed instead."
function connection(host::PageHost)
    while !host.closed
        socket = lock(() -> host.socket, host.changing)
        socket === nothing || return socket
        sleep(0.01)
    end
    return nothing
end

"Forget `socket` as the connection of the page of `host`: that page is gone."
gone!(host::PageHost, socket) = lock(() -> (host.socket === socket && (host.socket = nothing); nothing), host.changing)

"Take what the program posts to the page of `host`, until the host is closed."
function carry(host::PageHost)
    posted = WhiskHost.posted()
    while !host.closed
        # (not waiting in the channel: a closed host must not take what is for the next)
        isready(posted) || (sleep(0.005); continue)
        message = take!(posted)
        while true
            socket = connection(host)
            socket === nothing && return nothing
            sent = try
                Bonito.HTTP.WebSockets.send(socket, message)
                true
            catch failure
                failure isa Union{Bonito.HTTP.WebSockets.WebSocketError,Base.IOError} || rethrow()
                false
            end
            sent && break
            # that page was closed on the way: the message is for the next one
            gone!(host, socket)
        end
    end
    return nothing
end

"The next message of the page behind `socket`, or `nothing` when the page is gone."
function received(socket::Bonito.HTTP.WebSockets.WebSocket)
    Bonito.HTTP.WebSockets.isclosed(socket) && return nothing
    frame = try
        Bonito.HTTP.WebSockets.receive(socket)
    catch failure
        failure isa Union{Bonito.HTTP.WebSockets.WebSocketError,Base.IOError,EOFError} || rethrow()
        return nothing
    end
    return frame isa AbstractVector{UInt8} ? Vector{UInt8}(frame) : Vector{UInt8}(codeunits(String(frame)))
end

"Be the host of the page that connected with `socket`, until that page is gone."
function attend(host::PageHost, socket::Bonito.HTTP.WebSockets.WebSocket)
    incoming = lock(host.changing) do
        host.socket = socket
        host.incoming
    end
    while true
        message = received(socket)
        message === nothing && break
        # (whoever served this page may have stopped listening: then nobody reads it)
        isopen(incoming) && put!(incoming, message)
    end
    gone!(host, socket)
    return nothing
end

"""
    fresh_page(host; seconds = 60) -> messages

Have `host` begin with a page that has loaded nothing but the host's own: the page it
has loads anew, or the one that a browser is about to open is waited for, `seconds` at
most. Returns the channel of what that page sends.
"""
function fresh_page(host::PageHost; seconds::Real = 60)
    # what the program still posted to the last page goes there, not to the next one
    timedwait(() -> !isready(WhiskHost.posted()), seconds) === :ok ||
        error("the page of the host did not take what the program posted to it within $seconds s")
    incoming = lock(host.changing) do
        host.incoming = Channel{Vector{UInt8}}(Inf)
        socket = host.socket
        if socket !== nothing
            host.socket = nothing
            Bonito.HTTP.WebSockets.send(socket, UInt8[TO_PAGE.reload])
        end
        host.incoming
    end
    timedwait(() -> lock(() -> host.socket !== nothing, host.changing), seconds) === :ok ||
        error("no page connected to $(page_url(host)) within $seconds s: a browser has to open it")
    return incoming
end
