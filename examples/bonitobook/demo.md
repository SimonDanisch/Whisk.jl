# Julia in your browser

Nothing on this page talks to a server. Your browser has just downloaded Julia itself:
its runtime with the garbage collector and the task scheduler, an interpreter, BLAS and
LAPACK, and about 330 packages, among them [Makie](https://docs.makie.org). All of it
was compiled to one WebAssembly module by
[Whisk](https://github.com/SimonDanisch/Whisk.jl). The notebook you are looking at is
[BonitoBook](https://github.com/SimonDanisch/BonitoBook.jl), and it runs in that module
too: a cell is parsed, evaluated and plotted in this tab. You can switch off your
network and carry on.

**Running cells.** Press ▶ in the toolbar to run all cells. To run one, click into it and
press `Shift+Enter`, or use the ▶ among the cell's own buttons: they appear when the
mouse is over the cell, and on a phone when you tap it. Every cell can be edited, and
the `+` between two cells adds a new one. Running all of them takes a few seconds.

## A plot

Makie computes the plot in the module and draws it with WebGL. Change the function and
run the cell again.

```julia (editor=true, logging=false, output=true)
using WGLMakie
xs = range(0, 4pi; length = 200)
ys = sin.(xs) .* exp.(-xs ./ 8)
lines(xs, ys; linewidth = 3, axis = (; title = "computed in the browser"))
```

## A plot that reacts

The sliders live in the page. The function they call is Julia code in the module: it
computes the new curve on every move.

```julia (editor=true, logging=false, output=true)
App() do
    frequency = Bonito.Slider(1:0.25:12; value = 3)
    damping = Bonito.Slider(0:0.02:0.6; value = 0.12)
    xs = range(0, 4pi; length = 400)
    wave = map(frequency.value, damping.value) do f, d
        sin.(f .* xs) .* exp.(-d .* xs)
    end
    fig = Figure(size = (720, 320))
    ax = Axis(fig[1, 1]; title = "move the sliders")
    lines!(ax, xs, wave; linewidth = 3)
    ylims!(ax, -1.1, 1.1)
    DOM.div("frequency ", frequency, " damping ", damping, fig)
end
```

## Three dimensions

The Lorenz attractor, integrated by a loop written right here. Drag the plot to rotate
it, scroll to zoom. On a phone, tap the plot first: until then a finger on it scrolls
the page.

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
lines(lorenz(5000); color = 1:5000, colormap = :turbo, linewidth = 2)
```

## Linear algebra

The eigenvalues of a random matrix fill a disk (the circular law). LAPACK computes
them, compiled to WebAssembly like everything else.

```julia (editor=true, logging=false, output=true)
using LinearAlgebra
n = 300
values = eigvals(randn(n, n) ./ sqrt(n))
scatter(real.(values), imag.(values); markersize = 7,
        axis = (; aspect = DataAspect(), title = "eigenvalues of a random matrix"))
```

## Numbers of any size

`BigInt` and `BigFloat` are GMP and MPFR, also part of the module.

```julia (editor=true, logging=false, output=true)
factorial(big(60)), big(2)^127 - 1
```

```julia (editor=true, logging=false, output=true)
BigFloat(pi; precision = 600)
```

## What is fast and what is slow

There is no compiler in the page. What was compiled ahead of time runs at full speed:
the packages' own precompiled code, and everything this notebook does, because it was
run once when the page was built and what Julia compiled for it then went into the
module. Code that is new to the module, such as a function you write in a cell, runs
in Julia's interpreter, which takes about a microsecond per operation.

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

So keep your own loops short and let library functions do the heavy work: `sum`,
`sort`, `A * B`, `A \ b`, `eigen`, `svd` and what Makie does with your data are all
compiled.

## What to expect

**Works**

- Makie through WGLMakie: `lines`, `scatter`, `heatmap`, `surface`, `meshscatter`,
  `barplot`, `hist`, `density`, `band`, `pie`, `poly`, figures with several axes,
  legends and colorbars, `Axis3`, and 3D scenes you can rotate
- Bonito widgets and apps in a cell, as in the slider example
- `LinearAlgebra`, `Statistics`, `Random`, `Dates`, `Printf` and the other standard
  libraries
- tasks, `@async`, `sleep` and timers
- `BigInt`, `BigFloat`
- files, in a file system that lives in memory until you reload the page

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

Run the first cell before these: it holds the `using WGLMakie` they need. Then add a
cell with `+` and paste one:

```julia
grid = range(-3, 3; length = 60)
heatmap(grid, grid, [sin(x) * cos(y) for x in grid, y in grid])
```

```julia
grid = -2:0.2:2
surface(grid, grid, [exp(-(x^2 + y^2)) for x in grid, y in grid])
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
A = rand(500, 500)
@elapsed A * A
```

```julia
using Dates
now(), dayname(today())
```

```julia
task = @async (sleep(1); "a second later")
fetch(task)
```
