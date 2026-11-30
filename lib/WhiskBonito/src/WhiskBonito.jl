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
[`export_static`](@ref Bonito.export_static):

    Bonito.export_static("site/index.html", app; connection = WhiskConnection())
"""
module WhiskBonito

using Bonito
using Base.ScopedValues: ScopedValue, with
import MsgPack
import WhiskHost
using PrecompileTools: @compile_workload

export serve_page, exercise, interact, WhiskConnection

"""
    WhiskConnection()

The connection of a session whose frontend is the page hosting this module.

`widgets` is what a reader can operate in that page, as far as the app's DOM shows it
(`Bonito.extract_widgets`): what [`interact`](@ref) operates. `watched` are the
observables of the DOM that hold a part of the page: the widgets of what they come to
hold are noted as well.
"""
mutable struct WhiskConnection <: Bonito.FrontendConnection
    open::Bool
    const widgets::Vector{Any}
    const watched::Base.IdSet{Observable}
end
WhiskConnection() = WhiskConnection(true, Any[], Base.IdSet{Observable}())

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

"""
Whether `x` is something of a page that a reader operates: a widget whose states
Bonito's export knows (`Bonito.is_widget`), or one of those it has no states for, a
button and the inputs for text, numbers and ranges.
"""
isoperated(x) = Bonito.is_widget(x)
isoperated(::Union{Bonito.Button,Bonito.TextField,Bonito.NumberInput,Bonito.RangeSlider}) = true

"Note the widgets of `dom`, which still has them as objects, for [`interact`](@ref)."
function note_widgets!(session::Session{WhiskConnection}, dom)
    Bonito.walk_dom(x -> (note!(session, x); nothing), dom)
    return dom
end

function note!(session::Session{WhiskConnection}, x)
    known = session.connection.widgets
    isoperated(x) && !any(widget -> widget === x, known) && push!(known, x)
    return nothing
end
# An observable in the DOM shows what it holds, and a part of the page it holds has
# widgets of its own: those of now, and those of every part it shows later.
function note!(session::Session{WhiskConnection}, observable::Observable)
    watched = session.connection.watched
    observable in watched && return nothing
    push!(watched, observable)
    note_widgets!(session, observable[])
    on(value -> note_widgets!(session, value), session, observable)
    return nothing
end
# (a number or a text is no part of a page that could have widgets)
note!(::Session{WhiskConnection}, ::Observable{<:Union{Number,AbstractString,Symbol,Nothing}}) = nothing

"""
A page with Julia in it needs no recorded states: every state is computed when it is
asked for. What `record_states` is given, the widgets of `dom`, is what a reader
operates, so an app written for Bonito's static export says here what the export of a
module should compile ([`interact`](@ref)).
"""
Bonito.record_states(session::Session{WhiskConnection}, dom::Bonito.Hyperscript.Node) =
    Bonito.jsrender(session, note_widgets!(session, dom))

"Render `app` for the hosting page and hand it the page; returns the app's session."
function open_page(app::App)
    # no compression: zlib is not part of the wasm runtime
    session = Session(WhiskConnection(); asset_server = WhiskAssets(), compression_enabled = false)
    session.title = app.title
    # what the app's handler returns still has the widgets as objects
    dom = Bonito.jsrender(session, note_widgets!(session, Bonito.rendered_dom(session, app; apply_jsrender = false)))
    dom isa Bonito.Hyperscript.Node || (dom = DOM.div(dom))
    # the page is megabytes of text: `string` hands it on in one compiled call
    page = sprint(io -> Bonito.page_html(io, session, dom; favicon = app.favicon))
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
mutable struct Frontend
    const session::Session{WhiskConnection}
    const messages::Channel{Vector{UInt8}}
    "How many of the connection's widgets [`interact`](@ref) has got to."
    reached::Int
    "The most widgets it operates."
    const most::Int
    "The figures it has shown."
    const shown::Vector{Any}
end
Frontend(session::Session{WhiskConnection}, messages::Channel{Vector{UInt8}}; most::Int = 200) =
    Frontend(session, messages, 0, most, Any[])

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
    figures(session) -> figures

The figures that `session` has sent to its page. Without a plotting package there are
none; with WGLMakie loaded, each is a canvas that [`display_figure`](@ref) and
[`operate`](@ref) play the page's part for.
"""
figures(::Session) = ()

"""
    display_figure(frontend, figure)

Do what the page does when it shows `figure`. Until then Julia sends the page none of
the figure's changes, and nothing of what changing it takes would be compiled.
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

# --- an app as a page of its own -----------------------------------------------------
"""
Set while a script is read into the program of a page (`exported_app`): where the app
goes that the script exports.
"""
const EXPORTED = ScopedValue{Union{Nothing,Base.RefValue{Union{Nothing,App}}}}(nothing)

"""
    exported_app(mod, script) -> App

Read the Julia file `script` into the module `mod` and return the app it exports with
`Bonito.export_static(file, app; connection = WhiskConnection())`. This is how the
script becomes the program of its page: read into a package of its own while the
page's module is built, where that call says which app the page serves and builds
nothing.
"""
function exported_app(mod::Module, script::AbstractString)
    exported = Ref{Union{Nothing,App}}(nothing)
    with(() -> Base.include(mod, script), EXPORTED => exported)
    exported[] === nothing &&
        error("$script did not export an app: it has to call `Bonito.export_static(file, app; connection = WhiskConnection())`")
    return exported[]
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
    build_page(html_file, script, app; loaded, builddir, jobs, part_size, compiler, preview, snapshot) -> html_file

Build the page of `app`, which `script` exports, with `html_file` as its document.
`loaded` are the packages the script had loaded when it exported the app. The build is
Whisk's: this function gets its method when Whisk is loaded.
"""
function build_page end

"Whisk, the package that builds modules. It is loaded when a page is exported, and is no part of a module."
const WHISK = Base.PkgId(Base.UUID("5b8e3c11-c6c3-4a7d-9b5d-6f1d2c8e7a01"), "Whisk")

"""
    Bonito.export_static(html_file, app; connection = WhiskConnection())
    Bonito.export_static(html_file, app, WhiskConnection(); builddir, jobs, part_size, compiler, preview, snapshot)

Export `app` as a page that needs no server and still has Julia behind it: the Julia
side of the app runs in the page, in a WebAssembly module. `html_file` is the page's
document; the module and the files it reads are written next to it, compressed and in
parts that any static host serves. (The first form needs a Bonito whose `export_static`
hands the session it made on to `export_static(html_file, app, session)`.)

The call has to be made from a Julia file, a script or one that is `include`d: the
file becomes the program of the page. It is read once more while the module is built,
into a package of its own, so what it computes at top level is computed then and is
part of the module; this call then only says which app the page serves.

A module cannot compile anything once it runs. So the build opens the app natively
with a page that is not there, does what a reader can do ([`interact`](@ref): every
widget of the app's DOM, and every figure with the mouse), and compiles what Julia
compiled for that into the module. This is the counterpart of `Bonito.record_states`
for a page with Julia in it: no state is recorded, the code that computes the states is
compiled. An app that calls `record_states` works unchanged.

Until Julia has started, the page shows a still copy of the app, `preview.html` next to
it: Bonito's ordinary static export of the same app, which looks like the app and does
not answer (it answers by itself where the app records states with `record_states`).
`preview = false` leaves it out, and the page then says that it is loading.

The page starts from a snapshot: the build runs the module once (in node, version 26
or newer, which has to be on the `PATH`) up to where the app's packages are loaded, and
the page continues from that state, which saves it the seconds that loading them
takes. `snapshot = false` builds a page that loads them itself, and needs no node.

`compiler = true` puts Julia's compiler into the module: code that the build did not
see is then compiled in the page, where it is interpreted otherwise.

`builddir` keeps what later builds reuse (by default a directory of the first depot,
one per project): the first build of a project compiles every package the app loads to
WebAssembly, which takes minutes; later ones only what changed.
"""
function Bonito.export_static(html_file::String, app::App, session::Session{WhiskConnection}; options...)
    exported = EXPORTED[]
    if exported !== nothing
        # the script is being read into the program of its page: this is the app
        exported[] = app
        return session
    end
    script = Base.source_path(nothing)
    script === nothing &&
        error("an app can only be exported from a Julia file (a script, or a file that is `include`d): the file becomes the program of the page")
    # what the script has loaded up to here is what its program may load
    loaded = collect(keys(Base.loaded_modules))
    # the build is Whisk's, which a module must not load: it comes in here
    Base.require(WHISK)
    Base.invokelatest(build_page, html_file, script, app; loaded, options...)
    return session
end

# The same with the connection in the place of the session: for a Bonito whose
# `export_static` does not hand the session on yet.
Bonito.export_static(html_file::String, app::App, connection::WhiskConnection; options...) =
    Bonito.export_static(html_file, app, Session(connection; asset_server = WhiskAssets(), compression_enabled = false); options...)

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
