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

```julia (editor=true, logging=false, output=true)
error("an error in a cell")
```
