"""
The page's part for WGLMakie figures, when an app is served to a page that is not
there (`WhiskBonito.exercise`): what makes Julia compile, and so a module contain, what
figures do when they change and when a reader takes the mouse to them.
"""
module WhiskBonitoWGLMakieExt

using WhiskBonito, Bonito, WGLMakie
using WhiskBonito: Frontend, PageConnection, PageHost, inpage
using Bonito: Observables
using WGLMakie: Makie

# WGLMakie's JavaScript talks to Julia through observables: it reports the size of a
# figure's canvas, Julia answers with the figure, the page builds it and says so, and
# from then on Julia sends every change of the figure and the page sends what mouse and
# keyboard do on the canvas.
#
# A page that is not there does none of this, and then Julia never sends a change: all
# that an animation, a slider or a drag of the mouse makes a figure do would be missing
# from what the module has compiled.
@static if isdefined(WGLMakie, :page_links)
    # WGLMakie keeps them together itself, as the `PageLink` of each figure a session shows.
    const Canvas = WGLMakie.PageLink

    canvases(session::Session{PageConnection}) = WGLMakie.page_links(session)
else
    """
    The canvas of a figure, as the page that shows it knows it: its `scene`, and the
    observables for the size of the canvas, the serialized figure, the page's word that
    it has built it, and the events of the canvas. (What a WGLMakie that has
    `page_links` keeps as a `PageLink`; for the ones before it, up to 0.13.)
    """
    struct Canvas
        scene::Makie.Scene
        canvas_size::Observable{Any}
        serialized::Observable{Union{Nothing,Dict{Symbol,Any}}}
        initialized::Observable{Any}
        events::Observable{Dict{String,Any}}
    end

    # WGLMakie hands these observables to its JavaScript and keeps them in the listeners
    # it sets on them (`three_display`, `connect_scene_events!` of WGLMakie 0.13): they
    # are found by the variables those listeners capture.
    "The listeners WGLMakie set on `observable` that capture a variable called `name`."
    function capturing(observable::Observable, name::Symbol)
        return [listener for (_, listener) in Observables.listeners(observable)
                if parentmodule(typeof(listener)) === WGLMakie && hasfield(typeof(listener), name)]
    end

    function canvases(session::Session{PageConnection})
        observables = [entry.object for entry in values(session.session_objects) if entry.object isa Observable]
        found = Canvas[]
        # the listener on a canvas's size captures the rest, except for the events
        for size in observables, sized in capturing(size, :done_init)
            events = only(filter(observables) do observable
                any(listener -> listener.scene === sized.scene, capturing(observable, :e))
            end)
            push!(found, Canvas(sized.scene, size, sized.scene_serialized, sized.done_init, events))
        end
        # a figure is sent through one observable of this type, whatever its listeners are called
        sent = count(observable -> observable isa Observable{Union{Nothing,Dict{Symbol,Any}}}, observables)
        length(found) == sent ||
            error("the session shows $sent figures, and the page's part was found for $(length(found)) of them: WGLMakie's `three_display` has changed")
        return found
    end
end

canvases(::Session) = Canvas[]

__init__() = push!(WhiskBonito.FIGURE_SOURCES, canvases)

# A page that is there reports the size of the canvas and builds the figure itself.
function WhiskBonito.display_figure(::Frontend{PageHost}, canvas::Canvas)
    built = timedwait(() -> canvas.initialized[] !== nothing, 60.0; pollint = 0.01)
    built === :ok || error("the page did not build a figure of WGLMakie within a minute")
    canvas.initialized[] isa Exception && throw(canvas.initialized[])
    return nothing
end

function WhiskBonito.display_figure(frontend::Frontend{Nothing}, canvas::Canvas)
    frontend[canvas.canvas_size] = Any[size(canvas.scene)...]
    # Julia answers with the figure, or with what went wrong
    answered = timedwait(60.0; pollint = 0.01) do
        canvas.serialized[] !== nothing || canvas.initialized[] !== nothing
    end
    answered === :ok || error("WGLMakie did not answer the size of a canvas with its figure")
    canvas.initialized[] isa Exception && throw(canvas.initialized[])
    frontend[canvas.initialized] = true
    return nothing
end

"A scene and the scenes within it: a figure, its axes and what else it is laid out of."
scenes(scene::Makie.Scene) = Makie.Scene[scene; mapreduce(scenes, vcat, scene.children; init = Makie.Scene[])]

# A figure is operated in each of its areas (an axis takes the mouse differently from
# the figure around it, and a 3D axis from a 2D one): the mouse moves over it, drags
# with the left and with the right button, the wheel turns, and the view is reset (ctrl
# and a click). Then every attribute of its plots counts as changed once, so that the
# change of any one of them is something the module has compiled.
function WhiskBonito.operate(frontend::Frontend, canvas::Canvas)
    inpage(frontend, canvas.events) || return nothing
    # the messages of WGLMakie's JavaScript, at the pace it sends them; none once the
    # part of the page that had the figure is gone
    function event(message::Pair)
        inpage(frontend, canvas.events) || return nothing
        frontend[canvas.events] = Dict{String,Any}(message)
        sleep(0.04)
        return nothing
    end
    for area in unique(map(scene -> viewport(scene)[], scenes(canvas.scene)))
        # a JavaScript array arrives as a `Vector{Any}`
        path = [Any[(minimum(area) .+ along .* widths(area))...] for along in (0.3, 0.4, 0.5, 0.6, 0.7)]
        move() = foreach(position -> event("mouseposition" => position), path)
        move()
        for button in (1, 2)        # `buttons` of a mouse event: the left one, the right one
            event("mouseposition" => first(path))
            event("mousedown" => button)
            move()
            event("mouseup" => 0)
        end
        foreach(turn -> event("scroll" => Any[0.0, turn]), (1.0, 1.0, -1.0, -1.0))
        event("keydown" => Any["ControlLeft", "Control"])
        event("mousedown" => 1)
        event("mouseup" => 0)
        event("keyup" => "ControlLeft")
    end
    Makie.second_resolve(canvas.scene, :wgl_renderobject)
    return nothing
end

end # module WhiskBonitoWGLMakieExt
