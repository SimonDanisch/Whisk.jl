"""
Figures of RayMakie in an app that is operated while its module is built
(`WhiskBonito.exercise` with a `PageHost`): a page draws them itself, on its GPU, so
what there is to do is to wait until it has, and to take the mouse to them, so that
what a reader's mouse makes them do is compiled as well.
"""
module WhiskBonitoRayMakieExt

using WhiskBonito, Bonito, RayMakie
using WhiskBonito: Frontend, PageHost, inpage
using RayMakie: Makie, Mantle

__init__() = push!(WhiskBonito.FIGURE_SOURCES, RayMakie.page_figures)

"Wait until the screen of `figure` has presented `frames` more frames than it has now, `seconds` at most."
function drawn(figure::RayMakie.PageFigure; frames::Int = 5, seconds::Real = 900)
    start = figure.screen === nothing ? 0 : figure.screen.frames_presented[]
    arrived() = figure.failure !== nothing ||
                (figure.screen !== nothing && figure.screen.frames_presented[] >= start + frames)
    timedwait(arrived, seconds; pollint = 0.05) === :ok ||
        error("the page did not draw a figure of RayMakie within $seconds s")
    figure.failure === nothing || throw(figure.failure)
    return nothing
end

# The first frames take what the figure needs compiled: its kernels, and the code that
# sets them up.
WhiskBonito.display_figure(::Frontend{PageHost}, figure::RayMakie.PageFigure) = drawn(figure)

function WhiskBonito.display_figure(::Frontend{Nothing}, ::RayMakie.PageFigure)
    @warn "The app shows a figure of RayMakie, which only a page can draw: nothing of what the figure does is compiled into the module. An export with `WhiskConnection(browser = true)` operates the app in a page." maxlog = 1
    return nothing
end

"A scene and the scenes within it: a figure, its axes and what else it is laid out of."
scenes(scene::Makie.Scene) = Makie.Scene[scene; mapreduce(scenes, vcat, scene.children; init = Makie.Scene[])]

# The mouse moves over each area of the figure, drags with the left and with the right
# button, and the wheel turns: the messages of the page's canvas (Mantle's WebGPU
# executor), at the pace it sends them.
function WhiskBonito.operate(frontend::Frontend{PageHost}, figure::RayMakie.PageFigure)
    screen = figure.screen
    screen === nothing && return nothing
    events = Mantle.canvasevents(screen.window)
    function event(message...)
        inpage(frontend, events) || return nothing
        frontend[events] = Any[message...]
        sleep(0.04)
        return nothing
    end
    for area in unique(map(scene -> Makie.viewport(scene)[], scenes(figure.scene)))
        path = [Float64.(minimum(area) .+ along .* Makie.widths(area)) for along in (0.3, 0.4, 0.5, 0.6, 0.7)]
        move() = foreach(position -> event("pointer", position...), path)
        move()
        for button in (0, 2)        # `button` of a pointer event: the left one, the right one
            event("pointer", first(path)...)
            event("button", button, true)
            move()
            event("button", button, false)
        end
        foreach(turn -> event("scroll", 0.0, turn), (1.0, 1.0, -1.0, -1.0))
    end
    # what the moves made of the picture is drawn too
    drawn(figure; frames = 3, seconds = 120)
    return nothing
end
WhiskBonito.operate(::Frontend{Nothing}, ::RayMakie.PageFigure) = nothing

end # module WhiskBonitoRayMakieExt
