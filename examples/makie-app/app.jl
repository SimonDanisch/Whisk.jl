# A Bonito app with a Makie figure, exported as a page that needs no server: the Julia
# side of the app, with Makie, runs in the page.
#
#     julia --project=<a project with Bonito, WGLMakie, Whisk and its lib/ packages> examples/makie-app/app.jl
#
# writes the page to `site/` next to this file; serve that directory with any static
# file server. The first build of a project compiles every package the app loads to
# WebAssembly (about a quarter of an hour with Makie); later ones take a minute or two.
#
# The build opens the app once without a page, moves every slider, chooses every option
# and takes the mouse to the figure, and compiles what Julia compiled for that into the
# module: there is nothing to record or to list.

using Bonito, WGLMakie, WhiskBonito

# Top-level code runs when the page is built: the spiral is part of the page's module.
const SPIRAL = [Point2f(cos(t) * t, sin(t) * t) for t in range(0, 12pi; length = 600)]

app = App(; title = "A Makie app without a server") do
    size = Bonito.Slider(2:0.5:30; value = 8)
    colors = Bonito.Dropdown([:viridis, :turbo, :magma, :deep])
    turns = Bonito.Slider(1:0.25:6; value = 3)
    shown = map(n -> SPIRAL[1:round(Int, 100 * n)], turns.value)
    fig = Figure(size = (720, 560))
    ax = Axis(fig[1, 1]; aspect = DataAspect(), limits = (-40, 40, -40, 40),
              title = "drag to zoom, ctrl + click to reset")
    scatter!(ax, shown; markersize = size.value, color = map(points -> Float32.(eachindex(points)), shown),
             colormap = colors.value)
    DOM.div(DOM.h2("A Makie app without a server"),
            DOM.p("Julia and Makie run in this page. Marker size ", size, " colors ", colors, " turns ", turns),
            fig; style = "font-family: system-ui, sans-serif; max-width: 740px; margin: 2rem auto;")
end

Bonito.export_static(joinpath(@__DIR__, "site", "index.html"), app, WhiskConnection())
