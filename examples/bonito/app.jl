# A Bonito app that runs in the browser, without a server: the Julia side of the app
# is in a WebAssembly module, and the page talks to it by messages.
#
# The connection to the page: `connection.jl`, shared with the BonitoBook example.

using Bonito
include(joinpath(@__DIR__, "..", "..", "src", "host", "WhiskHost.jl"))
include("connection.jl")

function demo_app()
    return App() do
        slider = Bonito.Slider(1:100)
        squares = map(value -> "$(value)² = $(value^2), computed by Julia in this page", slider.value)
        button = Bonito.Button("count")
        clicks = Observable(0)
        on(_ -> clicks[] += 1, button.value)
        DOM.div(
            DOM.h2("A Bonito app without a server"),
            slider, DOM.p(squares),
            button, DOM.p(map(count -> "clicked $count times", clicks)))
    end
end

# Serves the app until the page is closed.
Base.@ccallable function bonito_serve()::Cint
    serve_page(demo_app())
    return 0
end
