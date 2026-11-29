# Julia in your browser

Everything on this page is computed in this tab: Julia's own runtime, BLAS and LAPACK,
[Makie](https://docs.makie.org) and about 330 packages, compiled to one WebAssembly
module by [Whisk](https://github.com/SimonDanisch/Whisk.jl), with
[BonitoBook](https://github.com/SimonDanisch/BonitoBook.jl) as the notebook. No server
takes part: you can switch off your network and carry on.

## A fractal that follows your hand

Every move of a slider iterates `z = z² + c` sixty times for 144 000 complex numbers,
in Julia, and Makie draws the Julia set with WebGL.

```julia (editor=true, logging=false, output=true)
using WGLMakie
App() do
    cr, ci = Bonito.Slider(-1:0.005:1; value = -0.8), Bonito.Slider(-1:0.005:1; value = 0.155)
    xs, ys = range(-1.7, 1.7; length = 480), range(-1.05, 1.05; length = 300)
    escape = map(cr.value, ci.value) do a, b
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
    DOM.div("c = ", cr.value, " + ", ci.value, "i ", cr, ci, fig)
end
```

Every cell on this page is live. Change the code and press `Shift+Enter` in the cell,
or use the ▶ among the cell's buttons (they appear when the mouse is over a cell, and
on a phone when you tap it). ▶ in the toolbar runs all cells, and the `+` between two
cells adds a new one.

## A surface in motion

A task advances the time thirty times a second; each frame is a new surface of 6400
points. Drag to rotate it while it moves, scroll to zoom. On a phone, tap the plot
first: until then a finger on it scrolls the page.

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
    play = Bonito.Button("▶ play again")
    frames = Observable(0)
    function animate()
        frames[] > 0 && return
        frames[] = 360
        @async while frames[] > 0 && isopen(session)
            clock[] += 0.12f0
            frames[] -= 1
            sleep(1 / 30)
        end
    end
    on(_ -> animate(), play.value)
    animate()
    DOM.div(fig, play)
end
```

## A simulation that never repeats

Two chemicals that diffuse and react (the Gray-Scott model) grow from a few seeds into
a coral. The loop below takes 40 steps of the simulation for every frame. `feed` and
`kill` decide what kind of pattern lives, also while it runs: try `feed` 0.037 with
`kill` 0.065 for spots that divide like cells, or 0.029 with 0.057 for a maze.

```julia (editor=true, logging=false, output=true)
App() do session
    n = 160
    feed = Bonito.Slider(0.01:0.001:0.08; value = 0.055)
    kill = Bonito.Slider(0.045:0.001:0.07; value = 0.062)
    u, v = ones(Float32, n, n), zeros(Float32, n, n)
    for _ in 1:24                                   # a few seeds
        i, j = rand(10:n-10), rand(10:n-10)
        v[i-3:i+3, j-3:j+3] .= 0.5f0
        u[i-3:i+3, j-3:j+3] .= 0.25f0
    end
    neighbours(a) = circshift(a, (1, 0)) .+ circshift(a, (-1, 0)) .+ circshift(a, (0, 1)) .+ circshift(a, (0, -1)) .- 4 .* a
    function step!(f, k)
        reaction = u .* v .* v
        u .+= 0.16f0 .* neighbours(u) .- reaction .+ f .* (1 .- u)
        v .+= 0.08f0 .* neighbours(v) .+ reaction .- (f + k) .* v
    end
    picture = Observable(copy(v))
    fig = Figure(size = (560, 560), figure_padding = 4)
    ax = Axis(fig[1, 1]; aspect = DataAspect())
    hidedecorations!(ax)
    heatmap!(ax, picture; colormap = :magma, colorrange = (0, 0.4), interpolate = true)
    more = Bonito.Button("▶ run on")
    frames = Observable(0)
    function simulate()
        frames[] > 0 && return
        frames[] = 900
        @async while frames[] > 0 && isopen(session)
            f, k = Float32(feed.value[]), Float32(kill.value[])
            for _ in 1:40
                step!(f, k)
            end
            picture[] = v
            frames[] -= 1
            sleep(1 / 30)
        end
    end
    on(_ -> simulate(), more.value)
    simulate()
    DOM.div("feed ", feed, " kill ", kill, fig, more)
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

There is no compiler in the page, though. What was compiled ahead of time runs at full
speed: the packages' own code, and everything this notebook does, because it was run
once when the page was built and what Julia compiled for it then went into the module.
Code that is new to the module, such as a function you write in a cell, runs in Julia's
interpreter, which takes about a microsecond per operation:

```julia (editor=true, logging=false, output=true)
x = rand(100_000)
function mysum(values)
    total = 0.0
    for value in values
        total += value
    end
    return total
end
compiled = @elapsed sum(x)          # Base's sum, compiled ahead of time
interpreted = @elapsed mysum(x)     # written in this cell, run by the interpreter
(; compiled, interpreted, factor = round(Int, interpreted / compiled))
```

So let library functions do the heavy work, as the cells above do: a line like
`z .= z .* z .+ c` is one call of compiled code for the whole array, and so are `sum`,
`sort`, `A * B`, `A \ b`, `eigen` and what Makie does with your data.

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

**Slow**

- loops and functions you write yourself, as shown above
- a library function called in a way nobody compiled ahead of time. A plot of a kind
  this notebook does not make can take a second or two, and `randn(10^6)` takes close
  to half a minute.

**Not there**

- `contourf`: Makie computes filled contours with a C++ library that is not in the
  module yet
- installing packages: only what is in the module can be loaded
- the network, threads and other processes
- sparse factorizations
- browsers other than those built on Chromium 137 or newer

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
