# A Bonito app with a Makie figure, as a page that needs no server: the Julia side of the
# app, with Makie, runs in the page. The file is a plain Bonito app; the site is built from
# outside (with Julia's compiler in the page: what the build did not see is compiled there):
#
#     julia --project=<a project with Bonito, WGLMakie and Whisk> -e 'using Whisk;
#         Whisk.export_site("examples/makie-app/app.jl", "examples/makie-app/site"; compiler = true)'
#
# Serve `site/` with any static file server. The first build of a project compiles every
# package the app loads to WebAssembly (about a quarter of an hour with Makie); later ones
# take a minute or two.
#
# The build serves the app once to a page that is not there, as Bonito's precompile
# workload does: WGLMakie shows the figure and takes the mouse to it, every slider is moved
# and every option chosen, and what Julia compiled for that is compiled into the module.
# There is nothing to record or to list.

using Bonito, WGLMakie

# Top-level code runs when the page is built: the spiral is part of the page's module.
const SPIRAL = [Point2f(cos(t) * t, sin(t) * t) for t in range(0, 12pi; length = 600)]

# What stands behind a widget in its row: for a slider its value, in a place as wide as
# the longest one and with digits of equal width. A value that takes more or less room
# as it changes would move the slider under the hand that drags it.
readout(widget) = DOM.span()
function readout(slider::Bonito.Slider)
    width = maximum(length ∘ string, slider.values[])
    return DOM.span(map(string, slider.value);
                    style = "min-width: $(width)ch; text-align: right; font-variant-numeric: tabular-nums; opacity: 0.7;")
end

"A panel of widgets: a row for each, with its name in front and, for a slider, its value behind."
function controls(rows::Pair...)
    cells = [cell for (name, widget) in rows
                  for cell in (DOM.span(name; style = "opacity: 0.7;"), DOM.div(widget), readout(widget))]
    return DOM.div(cells...; style = "display: grid; grid-template-columns: max-content minmax(0, 1fr) max-content; " *
                                     "align-items: center; gap: 0.9em 1em; margin: 1.2em 0;")
end

app = App(; title = "A Makie app without a server") do
    size = Bonito.Slider(2:0.5:30; value = 8)
    colors = Bonito.Dropdown([:viridis, :turbo, :magma, :deep])
    turns = Bonito.Slider(1:0.25:6; value = 3)
    shown = map(n -> SPIRAL[1:round(Int, 100 * n)], turns.value)
    # the figure has the dark look of the page: a card of its colors
    fig = with_theme(theme_dark(); backgroundcolor = "#182335", textcolor = :gray75) do
        fig = Figure(size = (720, 560))
        ax = Axis(fig[1, 1]; aspect = DataAspect(), limits = (-40, 40, -40, 40),
                  title = "drag to zoom, ctrl + click to reset")
        scatter!(ax, shown; markersize = size.value, color = map(points -> Float32.(eachindex(points)), shown),
                 colormap = colors.value)
        fig
    end
    # what the page looks like around the app: one column that is never wider than
    # the window, and a figure that shrinks with it
    look = DOM.style("""
        /* always dark, like the other demos: Bonito's widgets follow these variables */
        html:root {
            color-scheme: dark; background: #101724; color: #ecf2fa;
            --bonito-widget-bg: #182335; --bonito-widget-fg: #ecf2fa; --bonito-widget-border: #33425a;
            --bonito-widget-hover-bg: #22304a; --bonito-widget-muted-bg: #22304a; --bonito-widget-accent: #8de8d4;
        }
        body { margin: 0; }
        .app a { color: #8de8d4; text-underline-offset: 0.18em; }
        .app { font: 16px/1.5 system-ui, sans-serif; max-width: 720px; margin: 0 auto; padding: 1.5rem 1rem 3rem; }
        .app h2 { font-size: 1.5rem; margin: 0 0 0.3em; }
        .app p { margin: 0; opacity: 0.8; }
        .app input[type=range] { width: 100%; margin: 0; accent-color: #8de8d4; }
        .app canvas { max-width: 100%; height: auto !important; border-radius: 6px; }
        """)
    DOM.div(look,
            DOM.h2("A Makie app without a server"),
            DOM.p("Julia and Makie run in this page: what the sliders change is computed and drawn here."),
            controls("marker size" => size, "colors" => colors, "turns" => turns),
            fig,
            DOM.p(DOM.a("All Whisk demos"; href = "https://simondanisch.github.io/Whisk.jl/"); style = "margin-top: 1.2em;");
            class = "app")
end
