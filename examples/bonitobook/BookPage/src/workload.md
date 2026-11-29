# Workload

What this notebook does runs compiled in the page: `workload.jl` runs it natively
when the page is built. It has text with **bold**, `code`, a
[link](https://julialang.org) and a list:

- one
- two

```julia (editor=true, logging=false, output=true)
using WGLMakie
xs = range(0, 4pi; length = 200)
lines(xs, sin.(xs) .* exp.(-xs ./ 8); axis = (; title = "lines"))
```

```julia (editor=true, logging=false, output=true)
scatter(rand(200), rand(200); color = rand(200), markersize = 12)
```

```julia (editor=true, logging=false, output=true)
heatmap(rand(30, 30))
```

```julia (editor=true, logging=false, output=true)
fig = Figure(size = (600, 350))
ax = Axis(fig[1, 1]; title = "several plots", xlabel = "x", ylabel = "y")
barplot!(ax, 1:5, [3, 1, 4, 1, 5])
lines!(ax, 1:5, [1.0, 2, 3, 2, 1]; label = "line")
scatter!(ax, 1:5, [2.0, 1, 2, 3, 2]; label = "points")
axislegend(ax)
fig
```

```julia (editor=true, logging=false, output=true)
surface(rand(4, 4); axis = (; type = Axis3,))
```

```julia (editor=true, logging=false, output=true)
surface(-2:0.2:2, -2:0.2:2, [sin(x) * cos(y) for x in -2:0.2:2, y in -2:0.2:2])
```

```julia (editor=true, logging=false, output=true)
hist(randn(1000); bins = 30)
```

```julia (editor=true, logging=false, output=true)
fig = Figure()
ax, plot = heatmap(fig[1, 1], rand(20, 20))
Colorbar(fig[1, 2], plot)
fig
```

```julia (editor=true, logging=false, output=true)
contour(0:0.1:3, 0:0.1:3, [sin(x) * cos(y) for x in 0:0.1:3, y in 0:0.1:3])
```

```julia (editor=true, logging=false, output=true)
fig = Figure()
ax = Axis(fig[1, 1]; title = "with a legend")
lines!(ax, 0:0.1:6, sin; label = "sin")
lines!(ax, 0:0.1:6, cos; label = "cos")
axislegend(ax)
fig
```

```julia (editor=true, logging=false, output=true)
grid = range(-3, 3; length = 60)
heatmap(grid, grid, [sin(x) * cos(y) for x in grid, y in grid])
```

```julia (editor=true, logging=false, output=true)
grid = -2:0.2:2
surface(grid, grid, [exp(-(x^2 + y^2)) for x in grid, y in grid])
```

```julia (editor=true, logging=false, output=true)
meshscatter(rand(Point3f, 50); markersize = 0.05, color = rand(50))
```

```julia (editor=true, logging=false, output=true)
hist(randn(2000); bins = 40)
```

```julia (editor=true, logging=false, output=true)
pie([1, 2, 3])
```

```julia (editor=true, logging=false, output=true)
using Dates
now(), dayname(today())
```

```julia (editor=true, logging=false, output=true)
task = @async (sleep(0.1); "a moment later")
fetch(task)
```

```julia (editor=true, logging=false, output=true)
meshscatter(rand(Point3f, 30); markersize = 0.05)
```

```julia (editor=true, logging=false, output=true)
using LinearAlgebra
A = [2.0 1 0; 1 3 1; 0 1 4]
(eigvals(A), A \ [1.0, 2, 3], det(A), inv(A))
```

```julia (editor=true, logging=true, output=true)
println("Julia ", VERSION)
@show sum(abs2, 1:10)
1.0 < pi
```

```julia (editor=true, logging=false, output=true)
x = rand(1000); y = rand(1000)
(sum(abs2, x), sum(sqrt, 1:1000), maximum(x .* 2), sum(x .+ y), sum(x .* y), sum(x ./ 2),
 sum(sin.(x) .^ 2 .+ cos.(x) .^ 2), sum(exp.(x)), sum(abs.(x .- y)), length(map(sqrt, x)),
 sum([i^2 for i in 1:1000]), sort(x)[1], cumsum(x)[end], extrema(x))
```

```julia (editor=true, logging=false, output=true)
frequency = Bonito.Slider(1:0.25:12; value = 3)
damping = Bonito.Slider(0:0.02:0.6; value = 0.12)
xs = range(0, 4pi; length = 400)
wave = map(frequency.value, damping.value) do f, d
    sin.(f .* xs) .* exp.(-d .* xs)
end
App() do
    fig = Figure(size = (720, 320))
    ax = Axis(fig[1, 1]; title = "move the sliders")
    lines!(ax, xs, wave; linewidth = 3)
    ylims!(ax, -1.1, 1.1)
    DOM.div("frequency ", frequency, " damping ", damping, fig)
end
```

What a function of a cell calls is compiled here when the same call stands on its
own: natively the compiler makes it part of the function.

```julia (editor=true, logging=false, output=true)
f, d = 3.0, 0.12
sin.(f .* xs) .* exp.(-d .* xs)
Point3f(1.0, 2.0, 3.0)
```

The widgets of the page's notebook belong to its apps. Here the same apps have theirs
in global variables, which `workload.jl` finds: it moves the sliders and presses the
buttons.

```julia (editor=true, logging=false, output=true)
cr, ci = Bonito.Slider(-1:0.005:1; value = -0.8), Bonito.Slider(-1:0.005:1; value = 0.155)
fx, fy = range(-1.7, 1.7; length = 480), range(-1.05, 1.05; length = 300)
escape = map(cr.value, ci.value) do a, b
    z = complex.(fx, fy')
    steps = zeros(Float32, size(z))
    for _ in 1:60
        z .= z .* z .+ complex(a, b)
        steps .+= abs2.(z) .< 4
    end
    steps
end
App() do
    fig = Figure(size = (760, 470), figure_padding = 4)
    ax = Axis(fig[1, 1]; aspect = DataAspect())
    hidedecorations!(ax)
    heatmap!(ax, fx, fy, escape; colormap = :inferno, interpolate = true)
    DOM.div("c = ", cr.value, " + ", ci.value, "i ", cr, ci, fig)
end
```

```julia (editor=true, logging=false, output=true)
play = Bonito.Button("▶ play again")
clock = Observable(0f0)
on(_ -> (clock[] += 0.12f0), play.value)
App() do
    grid = range(-12f0, 12f0; length = 80)
    radius = hypot.(grid, grid')
    height = map(t -> sin.(radius .- t) ./ (1 .+ radius ./ 3), clock)
    fig = Figure(size = (760, 460), figure_padding = 4)
    ax = Axis3(fig[1, 1]; aspect = (1, 1, 0.35), elevation = 0.5, azimuth = 0.9,
               limits = (nothing, nothing, (-1, 1)), protrusions = 0)
    hidedecorations!(ax)
    surface!(ax, grid, grid, height; colormap = :deep, colorrange = (-0.6, 0.9))
    DOM.div(fig, play)
end
```

The lines of those apps and of the simulation, each on its own:

```julia (editor=true, logging=false, output=true)
z = complex.(fx, fy')
steps = zeros(Float32, size(z))
c = complex(-0.8, 0.155)
z .= z .* z .+ c
steps .+= abs2.(z) .< 4
grid = range(-12f0, 12f0; length = 80)
radius = hypot.(grid, grid')
t = 0.5f0
sin.(radius .- t) ./ (1 .+ radius ./ 3)
```

```julia (editor=true, logging=false, output=true)
u, v = ones(Float32, 160, 160), zeros(Float32, 160, 160)
i, j = rand(10:150), rand(10:150)
v[i-3:i+3, j-3:j+3] .= 0.5f0
u[i-3:i+3, j-3:j+3] .= 0.25f0
spread = circshift(u, (1, 0)) .+ circshift(u, (-1, 0)) .+ circshift(u, (0, 1)) .+ circshift(u, (0, -1)) .- 4 .* u
f, k = Float32(0.037), Float32(0.065)
reaction = u .* v .* v
u .+= 0.16f0 .* spread .- reaction .+ f .* (1 .- u)
v .+= 0.08f0 .* spread .+ reaction .- (f + k) .* v
picture = Observable(copy(v))
picture[] = v
milliseconds(seconds) = round(1000 * seconds; digits = 1)
milliseconds(0.0123)
```

```julia (editor=true, logging=false, output=true)
error("an error in a cell")
```
