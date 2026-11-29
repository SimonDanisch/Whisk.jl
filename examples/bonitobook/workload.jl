# What the readers of the page do, done once in an ordinary Julia process.
#
# A module cannot compile anything once it runs: what was not compiled when it was
# built runs in Julia's interpreter. So `build.jl` runs this file natively and lets
# Julia record every method it compiles on the way (`Whisk.observe_compilation`). The
# page's program, the package BookPage, compiles the recorded methods into its package
# image (BookPage/src/recorded.jl).
#
# It has to be a process of its own, and not BookPage's precompile workload: BonitoBook
# evaluates cells in a module it creates, which Julia does not allow while a package is
# precompiled. BookPage must not be loaded here either: what its image already holds
# would not be compiled again, and so not be recorded.

using Bonito, BonitoBook, WGLMakie, WhiskBonito
using Bonito: Observables
using WGLMakie: Makie

"""
The canvas of a figure, as the page that shows it knows it. WGLMakie's JavaScript
talks to Julia through observables: it reports the `size` of the canvas, Julia answers
with the figure (`serialized`), the page builds it and says so (`initialized`), and
from then on Julia sends every change of the figure and the page sends the `events`
of the canvas, what mouse and keyboard do there.

A page that is not there does none of this, and then Julia never sends a change: all
that an animation, a slider or a drag of the mouse makes a figure do would be missing
from the record. So the workload plays the page's part for every figure.
"""
struct Canvas
    scene::Makie.Scene
    size::Observable{Any}
    serialized::Observable{Union{Nothing,Dict{Symbol,Any}}}
    initialized::Observable{Any}
    events::Observable{Dict{String,Any}}
end

# WGLMakie hands these observables to its JavaScript and keeps them in the listeners it
# sets on them (`three_display`, `connect_scene_events!` of WGLMakie 0.13): they are
# found by the variables those listeners capture.
"The listeners WGLMakie set on `observable` that capture a variable called `name`."
function capturing(observable::Observable, name::Symbol)
    return [listener for (_, listener) in Observables.listeners(observable)
            if parentmodule(typeof(listener)) === WGLMakie && hasfield(typeof(listener), name)]
end

"The canvases of the figures that `session` has sent to its page."
function canvases(session::Session)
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
    figures = count(observable -> observable isa Observable{Union{Nothing,Dict{Symbol,Any}}}, observables)
    length(found) == figures ||
        error("the session shows $figures figures, and the page's part was found for $(length(found)) of them: WGLMakie's `three_display` has changed")
    return found
end

"Do what the page does when it shows a figure. From then on Julia sends its changes."
function display_figure(frontend, canvas::Canvas)
    frontend[canvas.size] = Any[size(canvas.scene)...]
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

"""
Do with a figure what a reader does with it, in each of its areas (an axis takes the
mouse differently from the figure around it, and a 3D axis from a 2D one): move the
mouse over it, drag with the left and with the right button, turn the wheel, and reset
the view (ctrl and a click). Then every attribute of its plots counts as changed once,
so that the change of any one of them is something the module has compiled.
"""
function operate(frontend, canvas::Canvas)
    # the messages of WGLMakie's JavaScript, at the pace it sends them
    event(message::Pair) = (frontend[canvas.events] = Dict{String,Any}(message); sleep(0.04))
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

"Do with a widget what a reader does with it: move a slider to two places, press a button."
function operate(frontend, slider::Bonito.Slider)
    for index in (length(slider.values[]) ÷ 3, 2 * length(slider.values[]) ÷ 3)
        frontend[slider.index] = index
        sleep(0.3)
    end
    return nothing
end
operate(frontend, button::Bonito.Button) = (frontend[button.value] = true; sleep(0.3); nothing)
operate(frontend, ::Any) = nothing

"""
    exercise_book(notebook; completions)

Use the notebook the way its readers will, with a page that is not there
(`WhiskBonito.exercise`): open it, run every cell, show its figures, operate them and
the widgets it keeps in global variables, let its animations run for a while, and ask
for the `completions` of what a reader might type.
"""
function exercise_book(notebook::AbstractString;
                       completions = ("prin", "Base.ma", "xs.", "using LinearAl", "lines(xs; col", "sin(1"))
    book = BonitoBook.create_book(notebook)
    exercise(App(() -> book; title = "workload")) do frontend
        BonitoBook.run_all!(book)
        figures = canvases(frontend.session)
        @info "workload: $(basename(notebook)) shows $(length(figures)) figures"
        foreach(canvas -> display_figure(frontend, canvas), figures)
        foreach(canvas -> operate(frontend, canvas), figures)
        cells = book.runner.mod
        for name in names(cells; all = true)
            # the cells were evaluated after this function was compiled
            isdefined(cells, name) && operate(frontend, Base.invokelatest(getglobal, cells, name))
        end
        for text in completions
            BonitoBook.get_completions(text, lastindex(text), cells)
        end
        # the cells' tasks draw their frames, and the session sends what they produced
        sleep(3.0)
    end
    return nothing
end

"Exercise the notebooks of the page: the one it shows, and one with more of what readers try."
function exercise_notebooks(notebooks = (joinpath(@__DIR__, "demo.md"), joinpath(@__DIR__, "BookPage", "src", "workload.md")))
    mktempdir() do directory
        for notebook in notebooks
            # a notebook keeps its settings next to its file
            exercise_book(cp(notebook, joinpath(directory, basename(notebook))))
        end
    end
    return nothing
end
