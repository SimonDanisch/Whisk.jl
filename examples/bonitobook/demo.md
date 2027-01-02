# Julia in your browser

Everything on this page is computed in this tab: Julia's own runtime, BLAS and LAPACK,
[Makie](https://docs.makie.org) and about 330 packages, compiled to one WebAssembly
module by [Whisk](https://github.com/SimonDanisch/Whisk.jl), with
[BonitoBook](https://github.com/SimonDanisch/BonitoBook.jl) as the notebook. No server
takes part: you can switch off your network and carry on. There are
[more Whisk demos](https://simondanisch.github.io/Whisk.jl/).

```julia (editor=false, logging=false, output=false)
# What the cells below share. (The editor of this cell is folded away, so that the page
# starts with pictures; the cell's buttons bring it back.)
using WGLMakie, Printf

"How a slider's value is written: with as many digits as its steps need."
function written(slider::Components.Slider)
    values = slider.values[]
    exact(digits) = all(value -> abs(round(value; digits) - value) < 1e-9, values)
    digits = something(findfirst(exact, 0:4), 5) - 1
    return value -> @sprintf("%.*f", digits, value)
end

# What stands at the end of a widget's row: for a slider its value. The place is as wide
# as the longest value and the digits are of equal width, so nothing moves while the
# slider is dragged.
readout(widget) = DOM.span()
function readout(slider::Components.Slider)
    text = written(slider)
    width = maximum(length ∘ text, slider.values[])
    DOM.span(map(text, slider.value); style = "min-width: $(width)ch; text-align: right; " *
             "font-variant-numeric: tabular-nums; color: var(--text-secondary);")
end

"""
    controls("name" => widget, ...; width = 760)

A panel of widgets: a row for each, with its name in front and, for a slider, its value
behind. It is `width` pixels wide, like the figure it stands above, or as wide as the
window if that is narrower.
"""
function controls(rows::Pair...; width = 760)
    name(text) = DOM.span(text; style = "color: var(--text-secondary);")
    # (a widget keeps its own width in its place; a slider fills it)
    cells = [cell for (text, widget) in rows for cell in (name(text), DOM.div(widget), readout(widget))]
    DOM.div(cells...; style = "display: grid; grid-template-columns: max-content minmax(0, 1fr) max-content; " *
            "align-items: center; gap: 0.7em 0.9em; max-width: $(width)px; margin: 0.6em 0 0.9em; " *
            "font-family: var(--text-font); font-size: var(--font-size-base);")
end

"""
    onscreen(session, element) -> Observable{Bool}

Whether `element` is in the window right now. The animations below look at it: they
run while somebody can see them, and rest otherwise.
"""
function onscreen(session, element)
    seen = Observable(false)
    Bonito.onload(session, element, js"""element =>
        new IntersectionObserver(entries => $(seen).notify(entries[0].isIntersecting)).observe(element)""")
    return seen
end
nothing
```

## A fractal that follows your hand

Every move of a slider iterates `z = z² + c` sixty times for 144 000 complex numbers,
in Julia, and Makie draws the Julia set with WebGL.

```julia (editor=true, logging=false, output=true)
App() do
    c_re = Components.Slider(-1:0.005:1; value = -0.8)
    c_im = Components.Slider(-1:0.005:1; value = 0.155)
    xs = range(-1.7, 1.7; length = 480)
    ys = range(-1.05, 1.05; length = 300)
    escape = map(c_re.value, c_im.value) do a, b
        z = complex.(xs, ys')
        steps = zeros(Float32, size(z))
        for _ in 1:60
            z .= z .* z .+ complex(a, b)
            steps .+= abs2.(z) .< 4
        end
        steps
    end
    fig = Figure(size = (760, 470), figure_padding = 4)
    ax = Axis(fig[1, 1]; aspect = DataAspect())
    hidedecorations!(ax)
    heatmap!(ax, xs, ys, escape; colormap = :inferno, interpolate = true)
    DOM.div(controls("real part of c" => c_re, "imaginary part" => c_im), fig)
end
```

Every cell on this page is live. Change the code and press `Shift+Enter` in the cell,
or use the run button among the cell's buttons (they appear when the mouse is over a
cell, and on a phone when you tap it). The run button in the toolbar runs all cells,
and the `+` between two cells adds a new one.

The widgets are BonitoBook's: `Components.Slider`, `Components.Dropdown`,
`Components.Button`. `controls`, which lays them out, is a few lines in a cell at the
top of the page whose editor is folded away.

## A surface in motion

A task advances the time thirty times a second, for as long as the plot is in the
window; each frame is a new surface of 6400 points. Drag to rotate it while it moves,
scroll to zoom. On a phone, tap the plot first: until then a finger on it scrolls the
page.

```julia (editor=true, logging=false, output=true)
App() do session
    grid = range(-12f0, 12f0; length = 80)
    radius = hypot.(grid, grid')
    clock = Observable(0f0)
    height = map(t -> sin.(radius .- t) ./ (1 .+ radius ./ 3), clock)
    fig = Figure(size = (760, 460), figure_padding = 4)
    ax = Axis3(fig[1, 1]; aspect = (1, 1, 0.35), elevation = 0.5, azimuth = 0.9,
               limits = (nothing, nothing, (-1, 1)), protrusions = 0)
    hidedecorations!(ax)
    surface!(ax, grid, grid, height; colormap = :deep, colorrange = (-0.6, 0.9))
    speed = Components.Slider(0:0.01:0.3; value = 0.12)
    page = DOM.div(controls("speed" => speed), fig)
    seen = onscreen(session, page)
    @async while isopen(session)
        seen[] && (clock[] += Float32(speed.value[]))
        sleep(1 / 30)
    end
    page
end
```

## A simulation that never repeats

Two chemicals that diffuse and react (the Gray-Scott model) grow from a few seeds into
a pattern. The loop below takes 40 steps of the simulation for every frame. How fast
the one chemical is fed and the other removed decides what lives: choose a pattern and
watch the old one turn into it, or move `feed` and `kill` yourself. Where nothing
survives, new seeds are sown.

```julia (editor=true, logging=false, output=true)
App() do session
    n = 160
    u, v = ones(Float32, n, n), zeros(Float32, n, n)
    # seeds of the second chemical
    function sow!()
        for (i, j) in zip(rand(10:n-10, 24), rand(10:n-10, 24))
            u[i-3:i+3, j-3:j+3] .= 0.25f0
            v[i-3:i+3, j-3:j+3] .= 0.5f0
        end
    end
    spread(a) = circshift(a, (1, 0)) .+ circshift(a, (-1, 0)) .+
                circshift(a, (0, 1)) .+ circshift(a, (0, -1)) .- 4 .* a
    function step!(f, k)
        reaction = u .* v .* v
        u .+= 0.16f0 .* spread(u) .- reaction .+ f .* (1 .- u)
        v .+= 0.08f0 .* spread(v) .+ reaction .- (f + k) .* v
    end
    kinds = ["coral" => (0.055, 0.062), "cells that divide" => (0.037, 0.065),
             "a maze" => (0.029, 0.057), "worms" => (0.078, 0.061),
             "restless spots" => (0.014, 0.054), "turbulence" => (0.026, 0.051)]
    kind = Components.Dropdown(first.(kinds))
    feed = Components.Slider(0.01:0.001:0.08; value = 0.055)
    kill = Components.Slider(0.045:0.001:0.07; value = 0.062)
    on(index -> ((feed[], kill[]) = last(kinds[index])), kind.option_index)
    seeds = Components.Button("new seeds")
    on(_ -> sow!(), seeds.value)
    sow!()
    picture = Observable(copy(v))
    fig = Figure(size = (560, 560), figure_padding = 4)
    ax = Axis(fig[1, 1]; aspect = DataAspect())
    hidedecorations!(ax)
    heatmap!(ax, picture; colormap = :magma, colorrange = (0, 0.4),
             interpolate = true)
    page = DOM.div(controls("pattern" => kind, "feed" => feed, "kill" => kill,
                            "" => seeds; width = 560), fig)
    seen = onscreen(session, page)
    @async while isopen(session)
        if seen[]
            # where nothing is left, it starts again
            maximum(v) < 0.1f0 && sow!()
            f, k = Float32(feed.value[]), Float32(kill.value[])
            foreach(_ -> step!(f, k), 1:40)
            picture[] = v
        end
        sleep(1 / 30)
    end
    page
end
```

## Three dimensions

The Lorenz attractor, integrated by a loop written right here. Drag the plot to rotate
it.

```julia (editor=true, logging=false, output=true)
function lorenz(n; sigma = 10.0, rho = 28.0, beta = 8 / 3, dt = 0.01)
    points = Vector{Point3f}(undef, n)
    x, y, z = 1.0, 1.0, 1.0
    for i in 1:n
        dx = sigma * (y - x)
        dy = x * (rho - z) - y
        dz = x * y - beta * z
        x, y, z = x + dx * dt, y + dy * dt, z + dz * dt
        points[i] = Point3f(x, y, z)
    end
    return points
end
lines(lorenz(6000); color = 1:6000, colormap = :turbo, linewidth = 2)
```

## Linear algebra

The eigenvalues of a random matrix fill a disk (the circular law). LAPACK computes
them, compiled to WebAssembly like everything else; the title says how long it took.

```julia (editor=true, logging=false, output=true)
using LinearAlgebra
n = 400
seconds = @elapsed values = eigvals(randn(n, n) ./ sqrt(n))
scatter(real.(values), imag.(values); markersize = 6, color = abs.(values), colormap = :viridis,
        axis = (; aspect = DataAspect(), title = "$n eigenvalues in $(round(Int, 1000 * seconds)) ms"))
```

## One figure, several views

A figure is a grid of axes, as in Makie everywhere else: a surface, the same function
as contour lines over a heat map with its color bar, and two histograms.

```julia (editor=true, logging=false, output=true)
xs = ys = range(-3, 3; length = 90)
x, y = xs, ys'
peaks = @. 3 * (1 - x)^2 * exp(-x^2 - (y + 1)^2) - 10 * (x / 5 - x^3 - y^5) * exp(-x^2 - y^2) -
           exp(-(x + 1)^2 - y^2) / 3
fig = Figure(size = (760, 620))
surface(fig[1, 1], xs, ys, peaks; colormap = :viridis, axis = (; type = Axis3, title = "surface"))
ax, map2d = heatmap(fig[1, 2], xs, ys, peaks; colormap = :viridis, axis = (; title = "heat map and contours"))
contour!(ax, xs, ys, peaks; color = :white, levels = 12, linewidth = 1)
Colorbar(fig[1, 3], map2d)
samples = randn(5000)
hist(fig[2, 1], samples; bins = 50, color = (:teal, 0.8), axis = (; title = "5000 normal numbers"))
hist(fig[2, 2:3], cumsum(randn(5000)) ./ 30; bins = 50, color = (:orange, 0.8), axis = (; title = "where a random walk has been"))
fig
```

## Numbers of any size

`BigInt` and `BigFloat` are GMP and MPFR, also part of the module.

```julia (editor=true, logging=false, output=true)
factorial(big(60)), big(2)^127 - 1
```

```julia (editor=true, logging=false, output=true)
BigFloat(pi; precision = 600)
```

## How fast is it

Library code runs as compiled WebAssembly. These are the times in your browser, in
milliseconds, for a matrix product, a system of equations, and sorting and adding a
million numbers:

```julia (editor=true, logging=false, output=true)
A = rand(400, 400)
million = rand(10^6)
milliseconds(seconds) = round(1000 * seconds; digits = 1)
(; product_400x400 = milliseconds(@elapsed A * A), solve_400x400 = milliseconds(@elapsed A \ million[1:400]),
   sort_million = milliseconds(@elapsed sort(million)), sum_million = milliseconds(@elapsed sum(million)))
```

Julia's compiler is in the page as well: its code generator and LLVM, compiled to
WebAssembly like everything else. What this notebook does was compiled when the page was
built. What is new, such as a function you write in a cell, is compiled here, in your
browser, when it is first called, as Julia does on your own computer:

```julia (editor=true, logging=false, output=true)
x = rand(1_000_000)
function mysum(values)
    total = 0.0
    for value in values
        total += value
    end
    return total
end
first_call = @elapsed mysum(x)      # compiles mysum, in this tab
second_call = @elapsed mysum(x)
library = @elapsed sum(x)           # Base's sum, compiled when the page was built
(; first_call, second_call, library)
```

Change `mysum` and run the cell again (Shift+Enter): the new version is compiled anew.

## What to expect

**Works**

- Makie through WGLMakie: `lines`, `scatter`, `heatmap`, `contour`, `surface`,
  `meshscatter`, `barplot`, `hist`, `density`, `band`, `pie`, `poly`, figures with
  several axes, legends and color bars, `Axis3`, and 3D scenes you can rotate
- Bonito widgets and apps in a cell: sliders, buttons, anything built from `DOM`
- `LinearAlgebra`, `Statistics`, `Random`, `Dates`, `Printf` and the other standard
  libraries
- tasks, `@async`, `sleep` and timers, as in the animations above
- `BigInt`, `BigFloat`
- files, in a file system that lives in memory until you reload the page
- the notebook itself: edit its style with the paint can in the toolbar, open the
  outline, export it

**Takes a moment**

- the first call of code that nobody compiled ahead of time, because Julia compiles it
  then: a few milliseconds for a small function of your own, a second for a plot of a
  kind this notebook does not make, several seconds for the first histogram. The
  second call is fast.

**Not there**

- `contourf`: Makie computes filled contours with a C++ library that is not in the
  module yet
- installing packages: only what is in the module can be loaded
- the network, threads and other processes
- sparse factorizations
- other browsers: the page is made for Chrome and Edge from version 137. Firefox starts it but is not supported yet, Safari cannot run it

## Things to try

Add a cell with `+` and paste one of these:

```julia
grid = range(-3, 3; length = 60)
heatmap(grid, grid, [sin(x) * cos(y) for x in grid, y in grid])
```

```julia
surface(rand(4, 4); axis = (; type = Axis3))
```

```julia
fig = Figure()
ax = Axis(fig[1, 1]; title = "with a legend")
lines!(ax, 0:0.1:6, sin; label = "sin")
lines!(ax, 0:0.1:6, cos; label = "cos")
axislegend(ax)
fig
```

```julia
meshscatter(rand(Point3f, 50); markersize = 0.05, color = rand(50))
```

```julia
hist(randn(2000); bins = 40)
```

```julia
using Dates
now(), dayname(today())
```

```julia
task = @async (sleep(1); "a second later")
fetch(task)
```
