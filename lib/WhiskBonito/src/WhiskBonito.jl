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
happen once while its module is built: see [`exercise`](@ref) and [`interact`](@ref).

An app that a script defines becomes such a page with Bonito's own export, see
[`WhiskConnection`](@ref):

    Bonito.export_static("site", Routes("/" => app); connection = WhiskConnection())
"""
module WhiskBonito

using Bonito
using Base.ScopedValues: ScopedValue, with
import MsgPack
import WhiskHost
using PrecompileTools: @compile_workload

export serve_page, exercise, interact, WhiskConnection, PageHost, page_url

"""
    PageConnection()

The connection of a session whose frontend is the page hosting this module: what an
app has while it runs in a page. (An export says that its pages should have that with
a [`WhiskConnection`](@ref).)

`widgets` is what a reader can operate in that page, as far as the app's DOM shows it
(`Bonito.extract_widgets`): what [`interact`](@ref) operates. `watched` are the
observables of the DOM that hold a part of the page: the widgets of what they come to
hold are noted as well.
"""
mutable struct PageConnection <: Bonito.FrontendConnection
    open::Bool
    const widgets::Vector{Any}
    const watched::Base.IdSet{Observable}
end
PageConnection() = PageConnection(true, Any[], Base.IdSet{Observable}())

Base.isopen(connection::PageConnection) = connection.open
Base.close(connection::PageConnection) = (connection.open = false; nothing)

# The program posts messages of three kinds, told apart by their first byte (`TO_PAGE`):
# the page to show (`P`), once, and then Bonito's own binary messages (`B`). A large one
# goes in pieces (`S` with their number, then each piece as it is), which the page puts
# together: what the message holds is not copied in Julia, the host copies each piece
# out of the module once.
function Base.write(::PageConnection, bytes::Vector{UInt8})
    WhiskHost.post(UInt8[TO_PAGE.bonito; bytes])
    return nothing
end
Base.write(connection::PageConnection, bytes::AbstractVector{UInt8}) = write(connection, Vector{UInt8}(bytes))

function Base.write(::PageConnection, message::Bonito.PackedMessage)
    if sizeof(message) < Bonito.PIECE_SIZE
        WhiskHost.post(Vector{UInt8}(Bonito.PackedMessage(vcat(Array[UInt8[TO_PAGE.bonito]], message.pieces))))
    else
        WhiskHost.post(UInt8[TO_PAGE.pieces; reinterpret(UInt8, UInt32[length(message.pieces)])])
        foreach(WhiskHost.post, message.pieces)
    end
    return nothing
end

function Bonito.serialize_binary(::PageConnection, message::Bonito.SerializedMessage)
    return message.compression ? Bonito.serialize_binary(message) : Bonito.PackedMessage(message)
end

# The JavaScript half: `window.whisk` is provided by the hosting page.
function Bonito.setup_connection(session::Session{PageConnection})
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

"""
Whether `x` is something of a page that a reader operates: a widget whose states
Bonito's export knows (`Bonito.is_widget`), or one of those it has no states for, a
button and the inputs for text, numbers and ranges.
"""
isoperated(x) = Bonito.is_widget(x)
isoperated(::Union{Bonito.Button,Bonito.TextField,Bonito.NumberInput,Bonito.RangeSlider}) = true

"Note the widgets of `dom`, which still has them as objects, for [`interact`](@ref)."
function note_widgets!(session::Session{PageConnection}, dom)
    Bonito.walk_dom(x -> (note!(session, x); nothing), dom)
    return dom
end

function note!(session::Session{PageConnection}, x)
    known = session.connection.widgets
    isoperated(x) && !any(widget -> widget === x, known) && push!(known, x)
    return nothing
end
# An observable in the DOM shows what it holds, and a part of the page it holds has
# widgets of its own: those of now, and those of every part it shows later.
function note!(session::Session{PageConnection}, observable::Observable)
    watched = session.connection.watched
    observable in watched && return nothing
    push!(watched, observable)
    note_widgets!(session, observable[])
    on(value -> note_widgets!(session, value), session, observable)
    return nothing
end
# (a number or a text is no part of a page that could have widgets)
note!(::Session{PageConnection}, ::Observable{<:Union{Number,AbstractString,Symbol,Nothing}}) = nothing

"""
A page with Julia in it needs no recorded states: every state is computed when it is
asked for. What `record_states` is given, the widgets of `dom`, is what a reader
operates, so an app written for Bonito's static export says here what the export of a
module should compile ([`interact`](@ref)).
"""
Bonito.record_states(session::Session{PageConnection}, dom::Bonito.Hyperscript.Node) =
    Bonito.jsrender(session, note_widgets!(session, dom))

"Render `app` for the hosting page and hand it the page; returns the app's session."
function open_page(app::App)
    # no compression: zlib is not part of the wasm runtime
    session = Session(PageConnection(); asset_server = WhiskAssets(), compression_enabled = false)
    session.title = app.title
    # what the app's handler returns still has the widgets as objects
    dom = Bonito.jsrender(session, note_widgets!(session, Bonito.rendered_dom(session, app; apply_jsrender = false)))
    dom isa Bonito.Hyperscript.Node || (dom = DOM.div(dom))
    # the page is megabytes of text: `string` hands it on in one compiled call
    page = sprint(io -> Bonito.page_html(io, session, dom; favicon = app.favicon))
    WhiskHost.post(string('P', page))
    return session
end

"""
Whether `data`, a message of the page, only says what a value in the page is: it
updates an observable that nothing of the app listens to. The answer to a question of
Julia's is such a message (`Bonito.evaljs_value`).
"""
function is_answer(session::Session, data::AbstractDict)
    get(data, "msg_type", nothing) == Bonito.UpdateObservable || return false
    root = Bonito.root_session(session)
    entry = lock(() -> get(root.session_objects, data["id"], nothing), root.deletion_lock)
    observable = entry isa Bonito.CachedEntry ? entry.object : entry
    observable isa Observable || return false
    # (Bonito's own listener, which tells the page of a change made in Julia, is on every observable the page has)
    return all(((_, listener),) -> listener isa Bonito.JSUpdateObservable, Bonito.Observables.listeners(observable))
end

"""
    relay(session, messages)

Pass the frontend's `messages` to `session` until the channel is closed.

The messages of a page are handled one after the other, in the order they arrive, with
one exception: what only answers a question of Julia's ([`is_answer`](@ref)) is taken
at once. A handler of the app may be waiting for something that is itself waiting for
such an answer: a frame of RayMakie holds the plots while it asks the page's GPU for
something, and a slider's handler wants to change one of them. Behind that handler
the answer would never be read.
"""
function relay(session::Session, messages::Channel{Vector{UInt8}})
    ordered = Channel{Any}(Inf)
    handling = @async for data in ordered
        try
            Bonito.process_message(session, data)
        catch failure
            # (as Bonito does for a session it reads itself: the page's next message is still handled)
            @warn "error while processing a message of the page" exception = (failure, catch_backtrace())
        end
    end
    for message in messages
        if isempty(message)
            @warn "empty message received from the page"
            continue
        end
        data = Bonito.deserialize_binary(message, session.compression_enabled)
        is_answer(session, data) ? Bonito.process_message(session, data) : put!(ordered, data)
    end
    close(ordered)
    wait(handling)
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

include("pagehost.jl")

"""
The frontend of a session that [`exercise`](@ref) serves: a page that is not there, or
the page of a [`PageHost`](@ref).
`frontend[observable] = value` does what the page does when a widget changes, for
example `frontend[slider.index] = 4` (a slider's page side sets its `index`).
"""
mutable struct Frontend{P}
    const session::Session{PageConnection}
    const messages::Channel{Vector{UInt8}}
    "The host of the page the session is served to (a `PageHost`), or `nothing` when there is no page: then whoever exercises the app plays the page's part."
    const page::P
    "How many of the connection's widgets [`interact`](@ref) has got to."
    reached::Int
    "The most widgets it operates."
    const most::Int
    "The figures it has shown."
    const shown::Vector{Any}
end
Frontend(session::Session{PageConnection}, messages::Channel{Vector{UInt8}}; most::Int = 200, page = nothing) =
    Frontend(session, messages, page, 0, most, Any[])

"Send `message`, as Bonito's JavaScript would, to the session of `frontend`."
send(frontend::Frontend, message::Dict{String,Any}) = put!(frontend.messages, MsgPack.pack(message))

"""
Whether the page of `frontend` has `observable`: the session sent it, and the part of
the page it came with has not been replaced since.
"""
function inpage(frontend::Frontend, observable::Observable)
    # the root session knows every object that was sent to the page
    return haskey(frontend.session.session_objects, Bonito.cache_key(frontend.session, observable))
end

function Base.setindex!(frontend::Frontend, value, observable::Observable)
    inpage(frontend, observable) ||
        error("the page does not have this observable: the session never sent it, or the part of the page it was in is gone")
    key = Bonito.cache_key(frontend.session, observable)
    send(frontend, Dict{String,Any}("msg_type" => Bonito.UpdateObservable, "id" => key, "payload" => value))
    return value
end

"""
    exercise(f = Returns(nothing), app::App; most = 200)

Serve `app` the way [`serve_page`](@ref) does, to a page that is not there: render it,
answer as a loaded page would, call `f(frontend)`, and close the session. `most` is the
number of widgets that [`interact`](@ref) operates at most.

This is for the precompile workload of a package whose app runs in a module. Call it
in a `PrecompileTools.@compile_workload` block with the app, and act in `f` as its
users will: set what the app's widgets set (`frontend[slider.index] = 4`), call the
app's own functions. `frontend.session` is the app's session.
"""
function exercise(f, app::App; most::Int = 200)
    messages = Channel{Vector{UInt8}}(Inf)
    session = open_page(app)
    frontend = Frontend(session, messages; most)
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
exercise(app::App; options...) = exercise(Returns(nothing), app; options...)

"""
    exercise(f, app::App, host::PageHost; most = 200)

Serve `app` to the page of `host`, which is there: a browser has it open, loads what
the app sends, and answers what the app asks it. Otherwise as above: `f(frontend)` is
called when the page has loaded the app, and what `f` sets through `frontend` reaches
the app as if the page's reader had done it.

This is for an app that cannot do without its page's answers, like one that draws on
a WebGPU device of the page.
"""
function exercise(f, app::App, host::PageHost; most::Int = 200)
    messages = fresh_page(host)
    session = open_page(app)
    frontend = Frontend(session, messages; most, page = host)
    relaying = @async relay(session, messages)
    try
        # the page says itself when it has loaded
        Bonito.wait_for_ready(session) === :success || error("the page of the host did not load the app")
        f(frontend)
    finally
        close(messages)
        wait(relaying)
        close(session)
    end
    return nothing
end
exercise(app::App, host::PageHost; options...) = exercise(Returns(nothing), app, host; options...)

"""
    operate(frontend, widget)

Do with `widget` in the page of `frontend` what a reader does with it: move a slider to
a few of its places, choose every option of a dropdown, tick and untick a checkbox,
press a button, confirm what an input for text or numbers holds. What this makes the
app do is what a module should have compiled.
Other things in a page are operated the same way by the packages they are from
(WGLMakie: a figure, with the mouse).
"""
function operate(frontend::Frontend, slider::Bonito.Slider; places::Int = 5)
    count = length(slider.values[])
    for index in unique(round.(Int, range(1, count; length = min(count, places))))
        act(frontend, slider.index, index) || break
    end
    return nothing
end
function operate(frontend::Frontend, dropdown::Bonito.Dropdown)
    for index in eachindex(dropdown.options[])
        act(frontend, dropdown.option_index, index) || break
    end
    return nothing
end
function operate(frontend::Frontend, checkbox::Bonito.Checkbox)
    for value in (!checkbox.value[], checkbox.value[])
        act(frontend, checkbox.value, value) || break
    end
    return nothing
end
operate(frontend::Frontend, button::Bonito.Button) = (act(frontend, button.value, true); nothing)
# What a reader enters is not known: the page reports the value that is there, which
# makes the app do with it what it does with any other.
operate(frontend::Frontend, input::Union{Bonito.TextField,Bonito.NumberInput,Bonito.RangeSlider}) =
    (act(frontend, input.value, input.value[]); nothing)
# A widget of another package that takes part in Bonito's export of states
# (`Bonito.is_widget`, `value_range`, `to_watch`): what the page sets is not known
# here, so the value it leads to is set, which is what the app reacts to.
function operate(frontend::Frontend, widget; places::Int = 5)
    Bonito.is_widget(widget) || return nothing
    values = collect(Bonito.value_range(widget))
    for index in unique(round.(Int, range(1, length(values); length = min(length(values), places))))
        Bonito.to_watch(widget)[] = values[index]
        settle(frontend)
    end
    return nothing
end

"""
    act(frontend, observable, value) -> Bool

Set `observable` to `value` as the page does, and let the app react
([`settle`](@ref)). `false`, with nothing done, if the page no longer has the
observable: the part of the page it was in has been replaced.
"""
function act(frontend::Frontend, observable::Observable, value)
    inpage(frontend, observable) || return false
    frontend[observable] = value
    settle(frontend)
    return true
end

"""
    settle(frontend)

Give the app the time to react to what the page did, and then do in the page what that
brought up: an observable that now shows another part of the page, with widgets and
figures of its own. They are operated right away, because the reader's next step may
replace that part again.
"""
function settle(frontend::Frontend)
    # what the app does in answer runs before this timer does
    sleep(0.2)
    appeared = show_figures(frontend)
    operate_widgets(frontend)
    foreach(figure -> operate(frontend, figure), appeared)
    return nothing
end

"Show the figures of the page that `frontend` has not shown yet, and return them."
function show_figures(frontend::Frontend)
    appeared = filter(figure -> !(figure in frontend.shown), collect(figures(frontend.session)))
    append!(frontend.shown, appeared)
    foreach(figure -> display_figure(frontend, figure), appeared)
    return appeared
end

"Operate the widgets of the page that `frontend` has not got to yet."
function operate_widgets(frontend::Frontend)
    widgets = frontend.session.connection.widgets
    appeared = frontend.reached+1:min(length(widgets), frontend.most)
    # operating one of them may bring up more: those are for whoever looks then
    frontend.reached = max(frontend.reached, last(appeared))
    foreach(index -> operate(frontend, widgets[index]), appeared)
    return nothing
end

"""
The functions that tell the figures of a session, `session -> figures`: one for each
plotting package whose figures an app can be operated with. The extension for the
package adds its function when it is loaded.
"""
const FIGURE_SOURCES = Function[]

"""
    figures(session) -> figures

The figures that `session` has sent to its page. Without a plotting package there are
none; with WGLMakie loaded, each of its figures is a canvas that
[`display_figure`](@ref) and [`operate`](@ref) play the page's part for, and with
RayMakie each is a figure that the page itself draws ([`FIGURE_SOURCES`](@ref)).
"""
figures(session::Session) = Any[figure for source in FIGURE_SOURCES for figure in source(session)]

"""
    display_figure(frontend, figure)

Do what the page does when it shows `figure`. Until then Julia sends the page none of
the figure's changes, and nothing of what changing it takes would be compiled. With a
page that is there (`frontend.page`), the page does it, and this waits until it has.
"""
function display_figure end

"""
    interact(frontend)

Do in the page of `frontend` what its reader can do, once: show its figures, operate
every widget of the app, and operate the figures ([`operate`](@ref)). It is what the
export of an app runs to find out what the module has to compile, and what a
`PrecompileTools` workload calls for an app of a package:

    exercise(interact, app)

It operates one thing after the other. What an app computes from several widgets
together is computed with the others at rest, which compiles the same code as any
other combination unless the app branches on their values.

Operating a widget can bring up more of the page: an observable that shows another
part of it, with widgets and figures of its own. Those are operated as soon as they
appear, before the widget that brought them up moves on ([`settle`](@ref)), up to the
number of widgets [`exercise`](@ref) was given: that is where an app which makes new
ones without end is left alone.
"""
function interact(frontend::Frontend)
    # the figures the page has from the start are operated last, when the widgets are through
    shown = show_figures(frontend)
    operate_widgets(frontend)
    widgets = frontend.session.connection.widgets
    length(widgets) > frontend.most &&
        @warn "The app showed more than $(frontend.most) widgets, and the rest were not operated: what only they make it do is not compiled into the module."
    foreach(figure -> operate(frontend, figure), shown)
    # the app's tasks draw their frames, and the session sends what they produced
    sleep(1.0)
    return nothing
end

# --- what an app needs of its machine while its module is built -------------------------
"""
    browser(url; options...) -> browser

Open `url` in a browser that this process starts and closes (`close(browser)`), and
that never shows on a desktop: the page of a [`PageHost`](@ref), for an app that is
operated while its module is built. With ElectronCall loaded it is a window of
Electron, with the GPU of the machine for WebGPU.
"""
function browser end

"""
    record_kernels(f, file)

Call `f()`, and write to `file` the GPU kernels that were looked up or compiled on the
way, in the tasks it started as well: what [`compile_kernels`](@ref) compiles again
while a package is precompiled. With Lava loaded.

A kernel is compiled for the device it runs on, when it is first launched, and a
module would compile it then, in the page, every time. A kernel that was compiled
while a package was precompiled is found with the package's image instead.
"""
function record_kernels end

"""
    compile_kernels(file) -> count

Compile the GPU kernels that [`record_kernels`](@ref) wrote to `file`, in the package
that is being precompiled: its image then has them compiled. Without the file nothing
is compiled, which changes how soon a page shows its first frame and nothing else.
"""
function compile_kernels end

# --- apps as a site of their own ------------------------------------------------------
"""
The files of a site's module, as [`build_site`](@ref) wrote them to the folder of the
site: the lists of the parts of the module and of its files, and of the memory it
starts from if it starts from a snapshot, with what the host had made for it.
"""
struct ModuleFiles
    wasm::String
    files::String
    snapshot::Union{Nothing,@NamedTuple{memory::String, made::String}}
end

"""
    WhiskConnection(; compiler = false, snapshot = true, browser = false, jobs = 3, part_size = 20 * 2^20,
                    builddir = nothing)

The connection of an export whose pages take Julia along:

    Bonito.export_static("site", Routes("/" => app); connection = WhiskConnection())

writes a site that needs no server and still has Julia behind it. The Julia side of
its apps runs in the page, in a WebAssembly module, which is written to the folder with
the files it reads, compressed and in parts that any static host serves. The pages of
a site share the module.

The call has to be made from a Julia file, a script or one that is `include`d: the
file becomes the program of the site. It is read once more while the module is built,
into a package of its own, so what it computes at top level is computed then and is
part of the module; the export then only says which app is at which place of the site.
A script exports one site.

A module cannot compile anything once it runs. So the build opens the apps natively
with a page that is not there, does what a reader can do ([`interact`](@ref): every
widget of an app's DOM, and every figure with the mouse), and compiles what Julia
compiled for that into the module. This is the counterpart of `Bonito.record_states`
for a page with Julia in it: no state is recorded, the code that computes the states is
compiled.

Until Julia has started, a page is what Bonito exports without a connection: it looks
like the app and does not answer (it answers by itself where the app records states
with `record_states`). It is shown paled, with the progress of the download below it,
and the app replaces it when Julia has rendered it.

The pages start from a snapshot: the build runs the module once (in node, version 26
or newer, which has to be on the `PATH`) up to where the apps' packages are loaded, and
a page continues from that state, which saves it the seconds that loading them takes.
`snapshot = false` builds pages that load them themselves, and needs no node.

`compiler = true` puts Julia's compiler into the module: code that the build did not
see is then compiled in the page, where it is interpreted otherwise.

`browser = true` operates the apps in a page that is there, in a browser that the build
starts and that is never shown (`WhiskBonito.browser`; ElectronCall has to be a package
of the project). An app that needs its page's answers cannot be operated without one:
a figure of RayMakie is drawn on a WebGPU device of its page. With Lava loaded, the GPU
kernels the apps needed there are compiled into the module as well
([`record_kernels`](@ref)).

`builddir` keeps what later builds reuse (by default a directory of the first depot,
one per project): the first build of a project compiles every package the apps load to
WebAssembly, which takes minutes; later ones only what changed. `jobs` is how many
packages are compiled at a time, `part_size` the size of the parts in bytes.

The folder is the one of the export's asset server, an `AssetFolder`, which is what
Bonito makes for an export of `Routes`.
"""
mutable struct WhiskConnection <: Bonito.FrontendConnection
    const compiler::Bool
    const snapshot::Bool
    const browser::Bool
    const jobs::Int
    const part_size::Int
    const builddir::Union{Nothing,String}
    "The module of the site once it is built, or what building it failed with."
    built::Union{Nothing,ModuleFiles,Exception}
end
WhiskConnection(; compiler::Bool = false, snapshot::Bool = true, browser::Bool = false, jobs::Integer = 3,
                part_size::Integer = 20 * 2^20, builddir::Union{Nothing,AbstractString} = nothing) =
    WhiskConnection(compiler, snapshot, browser, jobs, part_size, builddir, nothing)

# Nobody is at the other end while a site is written: its pages get their Julia, and
# with it a `PageConnection`, when they are opened.
Base.isopen(::WhiskConnection) = false
Base.close(::WhiskConnection) = nothing
Base.write(::WhiskConnection, ::AbstractVector{UInt8}) =
    error("the page of an export has no Julia to talk to until it has started its own")

"""
    page_place(assets) -> String

The place of the page that is being exported in its site: the path from the folder of
the site to the page's, `"."` for the front page. It is what tells the pages of a site
apart, when the site is written and in the program they share.

Only an export to a folder has places. A page with Julia in it is more than one file,
so it cannot be exported as one.
"""
page_place(assets::Bonito.AssetFolder) =
    join(splitpath(relpath(abspath(assets.current_dir), abspath(assets.folder))), '/')
page_place(::Bonito.AbstractAssetServer) = error("""
    A page that takes Julia along comes with files of its own, the module in parts, so it is exported to a folder:
        Bonito.export_static(folder, Routes("/" => app); connection = WhiskConnection())
    """)

"""
Set while a script is read into the program of its site (`exported_apps`): where the
apps go that the script exports, by their places in the site.
"""
const EXPORTED = ScopedValue{Union{Nothing,Dict{String,App}}}(nothing)

"""
    exported_apps(mod, script) -> Dict(place => app)

Read the Julia file `script` into the module `mod` and return the apps it exports with
`Bonito.export_static(folder, routes; connection = WhiskConnection())`, by their places
in the site ([`page_place`](@ref)). This is how the script becomes the program of its
site: read into a package of its own while the module is built, where that call says
which apps the pages serve and writes nothing.
"""
function exported_apps(mod::Module, script::AbstractString)
    exported = Dict{String,App}()
    with(() -> Base.include(mod, script), EXPORTED => exported)
    isempty(exported) &&
        error("$script did not export an app: it has to call `Bonito.export_static(folder, Routes(\"/\" => app); connection = WhiskConnection())`")
    return exported
end

"""
    compile_recorded(loaded, file) -> (compiled, unreadable)

Compile the methods of the `precompile(Tuple{...})` statements in `file`, which
`Whisk.observe_compilation` recorded when the page's program ran natively, into the
image of the package that is being precompiled: how many it compiled, and the
statements whose signature could not be turned back into a type (it names something
that is not a global of a package, or a value that does not print as valid Julia).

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

"""
    build_site(folder, script; loaded, builddir, jobs, part_size, compiler, snapshot, browser) -> ModuleFiles

Build the module of the site that `script` exports and write it to `folder`, with the
loader. `loaded` are the packages the script had loaded when it exported. The build is
Whisk's: this function gets its method when Whisk is loaded.
"""
function build_site end

"Whisk, the package that builds modules. It is loaded when a site is exported, and is no part of a module."
const WHISK = Base.PkgId(Base.UUID("5b8e3c11-c6c3-4a7d-9b5d-6f1d2c8e7a01"), "Whisk")

"""
The module of the site that is being exported with `connection` to `folder`: built
when the site's first page asks for it, and the same for the others.
"""
function module_files!(connection::WhiskConnection, folder::AbstractString)
    built = connection.built
    built isa ModuleFiles && return built
    # (the pages of a site are exported one by one: each would build, and fail, again)
    built isa Exception && throw(built)
    script = Base.source_path(nothing)
    script === nothing &&
        error("a site can only be exported from a Julia file (a script, or a file that is `include`d): the file becomes the program of its pages")
    # what the script has loaded up to here is what its program may load
    loaded = collect(keys(Base.loaded_modules))
    options = (; connection.compiler, connection.snapshot, connection.browser, connection.jobs, connection.part_size)
    connection.builddir === nothing || (options = (; options..., builddir = connection.builddir))
    # the build is Whisk's, which a module must not load: it comes in here
    Base.require(WHISK)
    try
        connection.built = Base.invokelatest(build_site, folder, script; loaded, options...)::ModuleFiles
    catch failure
        connection.built = failure::Exception
        rethrow()
    end
    return connection.built
end

"""
The script that starts Julia in a page (`boot.js`), with what it needs to know: where
the loader and the `files` of the module are, seen from the page, and the `program` it
runs in the module.
"""
function boot_script(files::ModuleFiles, assets::Bonito.AssetFolder, program::AbstractString)
    # from the page's folder to that of the site, where the module is
    up = join(splitpath(relpath(abspath(assets.folder), abspath(assets.current_dir))), '/') * "/"
    snapshot = files.snapshot
    from = snapshot === nothing ? (;) : (; dataMemory = up * snapshot.memory, dataMade = up * snapshot.made)
    return DOM.script(read(joinpath(@__DIR__, "boot.js"), String); type = "module", id = "whisk-boot",
                      dataLoader = up * "whisk.mjs", dataWasm = up * files.wasm, dataFiles = up * files.files,
                      dataProgram = String(program), from...)
end

"""
    write_page(io, app, assets, files, program; options...)

Write the page of `app` for a site whose module is in the folder of `assets`, as the
`files` say.

The page is what Bonito exports without a connection, since that is what it is until
Julia runs: a still copy of the app, figures included. Added to it is the script that
starts Julia from the module (`boot.js`), runs `program` in it, and lets the page that
the program renders replace the copy. `program` is Julia code that serves the app to
the page hosting the module ([`serve_page`](@ref)) for as long as the page is open.

An export with a [`WhiskConnection`](@ref) writes its pages with this. A module that is
built in another way gets its page here as well (examples/bonitobook).
"""
function write_page(io::IO, app::App, assets::Bonito.AssetFolder, files::ModuleFiles, program::AbstractString; options...)
    # (a session of its own, with the connection that says there is none: WGLMakie
    # up to 0.13 draws a figure into a page without Julia only for `Bonito.NoConnection`)
    still = Session(Bonito.NoConnection(); asset_server = assets)
    still.title = app.title
    try
        dom = Bonito.session_dom(still, app; html_document = true, options...)
        head, _, _ = Bonito.find_head_body(dom)
        # The first script of the page, so that the module is on its way while Bonito's
        # own scripts and those of the app are loaded; behind what says how the page is
        # to be read (its character set has to come early in the file).
        parts = Bonito.Hyperscript.children(head)
        said = findlast(part -> part isa Bonito.Hyperscript.Node && Bonito.Hyperscript.tag(part) in ("meta", "title"), parts)
        insert!(parts, something(said, 0) + 1, boot_script(files, assets, program))
        Bonito.print_as_page(io, dom)
    finally
        close(still)
    end
    return nothing
end

"""
    Bonito.page_html(io, session::Session{WhiskConnection}, app::App)

The page of `app` in an export with a [`WhiskConnection`](@ref), which is where
Bonito's `export_static` arrives for each page of the site: [`write_page`](@ref), with
the module in the site's folder, which the first page of a site builds, and the program
that serves the app of this page's place.

While the script is read into the program of its site, nothing is written: the app is
noted for its place (`exported_apps`).
"""
function Bonito.page_html(io::IO, session::Session{WhiskConnection}, app::App; options...)
    assets = session.asset_server
    place = page_place(assets)
    exported = EXPORTED[]
    if exported !== nothing
        haskey(exported, place) &&
            error("the script exports two pages to the same place of a site ($place): a script exports one site, with its pages in one `Routes`")
        exported[place] = app
        return nothing
    end
    files = module_files!(session.connection, abspath(assets.folder))
    # (every page continues from the same snapshot: its random numbers have to be its own)
    load = files.snapshot === nothing ? "using WhiskAppCompiled" : "import Random; Random.seed!()"
    return write_page(io, app, assets, files, "$load; WhiskAppCompiled.serve($(repr(String(place))))"; options...)
end

@compile_workload begin
    slider = Bonito.Slider(1:10)
    clicks = Observable(0)
    app = App() do
        button = Bonito.Button("count")
        on(_ -> clicks[] += 1, button.value)
        DOM.div(DOM.h2("workload"), slider, DOM.p(map(value -> "value $(value)", slider.value)),
                button, DOM.p(map(count -> "clicked $count times", clicks)))
    end
    exercise(interact, app)
end

end # module WhiskBonito
