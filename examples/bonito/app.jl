# A Bonito app that runs in the browser, without a server: the Julia side of the app
# is in a WebAssembly module, and the page talks to it by messages (WhiskBonito).
#
#     julia --project=<a project with Bonito, Whisk and its lib/ packages> examples/bonito/app.jl
#
# writes the page to `site/` next to this file; serve that directory with any static
# file server and open it in a browser with JavaScript Promise Integration (Chromium
# 137 or newer). See `examples/makie-app` for an app with a figure.

using Bonito, WhiskBonito

app = App(; title = "A Bonito app without a server") do
    slider = Bonito.Slider(1:100)
    squares = map(value -> "$(value)² = $(value^2), computed by Julia in this page", slider.value)
    button = Bonito.Button("count")
    clicks = Observable(0)
    on(_ -> clicks[] += 1, button.value)
    DOM.div(
        DOM.h2("A Bonito app without a server"),
        slider, DOM.p(squares),
        button, DOM.p(map(count -> "clicked $count times", clicks));
        style = "font-family: system-ui, sans-serif; max-width: 740px; margin: 2rem auto;")
end

Bonito.export_static(joinpath(@__DIR__, "site"), Routes("/" => app); connection = WhiskConnection())
