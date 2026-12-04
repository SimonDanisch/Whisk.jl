# A Bonito app that runs in the browser, without a server: the Julia side of the app,
# its observables and what reacts to them, is in a WebAssembly module in the page. The
# file is a plain Bonito app; the site is built from outside:
#
#     julia --project=<a project with Bonito and Whisk> -e 'using Whisk; Whisk.export_site("examples/bonito/app.jl", "examples/bonito/site")'
#
# Serve `site/` with any static file server and open it in Chrome or Edge 137 or newer.
# See `examples/makie-app` for an app with a figure.

using Bonito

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
