# Check a built page in a real browser engine, from a Julia session:
#
#     include("test/browser.jl")
#     page = open_page("test/out/book")          # serves the directory, opens index.html
#     page = open_url("https://example.org/")    # or a page that is already served
#     wait_for(page, "document.querySelector('canvas') !== null")
#     evaluate(page, "document.title")
#     click(page, 800, 40)
#     screenshot(page, "book.png")
#     console(page)                               # what the page and its workers logged
#     close(page)
#
# Needs ElectronCall and Bonito (for its HTTP server) in the active project, and a
# display: on a machine without one, start `Xvfb :99` and set `ENV["DISPLAY"] = ":99"`.

using ElectronCall
import Bonito

"A page shown in an Electron window, and the server of its directory if it is a local one."
struct BrowserPage
    server::Any
    application::ElectronCall.Application
    window::ElectronCall.Window
end

function content_type(path::AbstractString)
    extension = last(splitext(path))
    return get(Dict(".wasm" => "application/wasm", ".mjs" => "text/javascript", ".js" => "text/javascript",
                    ".html" => "text/html; charset=utf-8", ".css" => "text/css"),
               extension, "application/octet-stream")
end

"""
    open_page(directory; port = 8765, file = "index.html", width = 1400, height = 1000) -> BrowserPage

Serve `directory` on `127.0.0.1:port` and open `file` in a new Electron window.
"""
function open_page(directory::AbstractString; port::Integer = 8765, file::AbstractString = "index.html",
                   width::Integer = 1400, height::Integer = 1000)
    root = abspath(directory)
    server = Bonito.HTTP.serve!("127.0.0.1", port) do request
        name = lstrip(Bonito.HTTP.URI(request.target).path, '/')
        path = joinpath(root, isempty(name) ? file : name)
        (occursin("..", name) || !isfile(path)) && return Bonito.HTTP.Response(404, "not found")
        return Bonito.HTTP.Response(200, ["Content-Type" => content_type(path)], read(path))
    end
    return open_url("http://127.0.0.1:$port/$file"; server, width, height)
end

"""
    open_url(url; width = 1400, height = 1000) -> BrowserPage

Open the page at `url` in a new Electron window. WebGL is rendered in software, so
that it also works without a GPU.

The window is never shown: nothing appears on the desktop of whoever works at the
machine, and nothing takes the keyboard focus from them.
"""
function open_url(url::AbstractString; server = nothing, width::Integer = 1400, height::Integer = 1000)
    application = ElectronCall.Application(;
        additional_electron_args = ["--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--ignore-gpu-blocklist",
                                    # in a Wayland session too: there, `capturePage` of an
                                    # offscreen window answers once and then never again
                                    "--ozone-platform=x11"])
    # the page's console, that of its workers, and the end of a process are kept in the
    # main process
    run(application, """
    (() => {
        const { app } = require('electron');
        global.pageLog = [];
        app.on('web-contents-created', (_event, contents) => {
            contents.on('console-message', (event) => global.pageLog.push(event.message));
        });
        app.on('render-process-gone', (_event, _contents, details) =>
            global.pageLog.push('render process gone: ' + details.reason + ' (exit code ' + details.exitCode + ')'));
        app.on('child-process-gone', (_event, details) =>
            global.pageLog.push(details.type + ' process gone: ' + details.reason + ' (exit code ' + details.exitCode + ')'));
        return 1;
    })()
    """)
    # The window opens empty and is then told to load the page, without waiting for
    # it: a page that hangs while it loads would otherwise hang this call.
    # A hidden window paints no frames (no layout after a resize, no
    # requestAnimationFrame): rendered offscreen, the page runs as in a window that
    # is looked at.
    window = ElectronCall.Window(application, ElectronCall.URI("about:blank"); width, height, show = false,
                                 webPreferences = Dict{String,Any}("offscreen" => true, "backgroundThrottling" => false))
    run(application, """
    (() => {
        const { BrowserWindow } = require('electron');
        BrowserWindow.fromId($(window.id)).loadURL($(repr(url)));
        return 1;
    })()
    """)
    return BrowserPage(server, application, window)
end

"""
    evaluate(page, js; seconds = 10)

The value of the JavaScript expression `js` in the page. A page that does not answer
within `seconds` (it is busy, or its process has ended) is an error; `console(page)`
then tells more.
"""
function evaluate(page::BrowserPage, js::AbstractString; seconds::Real = 10)
    # asked through the main process, which stays responsive whatever the page does
    answer = run(page.application, """
    (async () => {
        const { BrowserWindow } = require('electron');
        const contents = BrowserWindow.fromId($(page.window.id)).webContents;
        if (contents.isCrashed()) return { failed: 'the process of the page has ended' };
        const late = new Promise((resolve) => setTimeout(() => resolve({ failed: 'the page did not answer' }), $(round(Int, 1000 * seconds))));
        const value = contents.executeJavaScript($(repr(js))).then((value) => ({ value }), (error) => ({ failed: String(error) }));
        return Promise.race([value, late]);
    })()
    """)
    haskey(answer, "failed") && error(answer["failed"])
    return get(answer, "value", nothing)
end

"""
    wait_for(page, condition; seconds = 120, interval = 0.5) -> Bool

Wait until the JavaScript expression `condition` is true in the page. Returns whether
it became true in time.
"""
function wait_for(page::BrowserPage, condition::AbstractString; seconds::Real = 120, interval::Real = 0.5)
    deadline = time() + seconds
    while time() < deadline
        evaluate(page, "Boolean($condition)") === true && return true
        sleep(interval)
    end
    return false
end

"Click the left mouse button at the position `(x, y)` of the window, as a user would."
function click(page::BrowserPage, x::Real, y::Real)
    run(page.application, """
    (() => {
        const { BrowserWindow } = require('electron');
        const contents = BrowserWindow.fromId($(page.window.id)).webContents;
        const at = { x: $(round(Int, x)), y: $(round(Int, y)), button: 'left', clickCount: 1 };
        contents.sendInputEvent({ type: 'mouseMove', ...at });
        contents.sendInputEvent({ type: 'mouseDown', ...at });
        contents.sendInputEvent({ type: 'mouseUp', ...at });
        return 1;
    })()
    """)
    return nothing
end

"""
    press(page, key; modifiers = String[])

Press and release `key` (an Electron key code: `"A"`, `"Enter"`, `"Backspace"`, ...)
with `modifiers` held (`"control"`, `"shift"`, `"alt"`, `"meta"`).
"""
function press(page::BrowserPage, key::AbstractString; modifiers::Vector{String} = String[])
    run(page.application, """
    (() => {
        const { BrowserWindow } = require('electron');
        const contents = BrowserWindow.fromId($(page.window.id)).webContents;
        const event = { keyCode: $(repr(key)), modifiers: [$(join(repr.(modifiers), ", "))] };
        contents.sendInputEvent({ type: 'keyDown', ...event });
        contents.sendInputEvent({ type: 'keyUp', ...event });
        return 1;
    })()
    """)
    return nothing
end

"Type `text` into whatever has the keyboard focus, one character after the other."
function type_text(page::BrowserPage, text::AbstractString)
    run(page.application, """
    (() => {
        const { BrowserWindow } = require('electron');
        const contents = BrowserWindow.fromId($(page.window.id)).webContents;
        for (const character of $(repr(text))) contents.sendInputEvent({ type: 'char', keyCode: character });
        return 1;
    })()
    """)
    return nothing
end

"""
    insert_text(page, text)

Insert `text` into whatever has the keyboard focus, the way a paste does: the text is
left as it is (an editor does not complete brackets or quotes in it). It does not go
through the clipboard, which answers late or not at all on a display without a
window manager.
"""
function insert_text(page::BrowserPage, text::AbstractString)
    run(page.application, """
    (async () => {
        const { BrowserWindow } = require('electron');
        await BrowserWindow.fromId($(page.window.id)).webContents.insertText($(repr(text)));
        return 1;
    })()
    """)
    return nothing
end

"What the page and its workers wrote to the console, one entry per message."
console(page::BrowserPage) = Vector{String}(run(page.application, "global.pageLog"))

"Write a PNG of what the window shows to `path`; returns its size as `(width, height)`."
function screenshot(page::BrowserPage, path::AbstractString)
    size = run(page.application, """
    (async () => {
        const { BrowserWindow } = require('electron');
        const image = await BrowserWindow.fromId($(page.window.id)).webContents.capturePage();
        require('fs').writeFileSync($(repr(abspath(path))), image.toPNG());
        return [image.getSize().width, image.getSize().height];
    })()
    """)
    return (Int(size[1]), Int(size[2]))
end

"Close the window and the server. An application that does not answer (its page hangs) is killed."
function Base.close(page::BrowserPage)
    closing = @async (close(page.window); close(page.application))
    timedwait(() -> istaskdone(closing), 10) === :ok || kill(page.application.proc)
    page.server === nothing || close(page.server)
    return nothing
end
