# Makie cheatsheet for this notebook

## Rules for every answer

- The notebook runs WGLMakie. Start the code with `using WGLMakie` and load no other plotting package. Never call `activate!`.
- Create the figure and axis, then add plots with the mutating functions that end in `!`: `fig = Figure()`, `ax = Axis(fig[1, 1])`, `lines!(ax, x, y)`.
- The last line of the code block is the figure: `fig`. Do not call `display`.
- Use one name for the figure (`fig`) throughout.
- Define all data inside the code block.
- Functions without `!` create a new figure, axis and plot at once: `fig, ax, plt = lines(x, y)`. With a grid position they create a new axis there: `ax2, plt2 = scatter(fig[1, 2], x, y)`.

## A complete answer

```julia
using WGLMakie

x = range(0, 10; length = 200)
fig = Figure()
ax = Axis(fig[1, 1]; title = "Two series", xlabel = "time", ylabel = "value")
lines!(ax, x, sin.(x); label = "sin", color = :steelblue, linewidth = 3)
lines!(ax, x, cos.(x); label = "cos", color = :orange, linestyle = :dash)
axislegend(ax; position = :rb)
fig
```

## Lines and scatter

`lines!(ax, x, y)`, `scatter!(ax, x, y)` and `scatterlines!(ax, x, y)` take vectors, a vector of points, or a function with a range: `lines!(ax, 0..10, sin)`.

- line attributes: `color`, `linewidth`, `linestyle = :dash` (`:dot`, `:dashdot`), `label`
- marker attributes: `color`, `markersize`, `marker = :circle` (`:rect`, `:diamond`, `:utriangle`, `:cross`, `:xcross`, `:star5`), `strokewidth`, `strokecolor`, `label`

```julia
using WGLMakie

x = 1:10
y = x .^ 2
fig = Figure()
ax = Axis(fig[1, 1])
scatter!(ax, x, y; marker = :diamond, markersize = 15, color = :red, strokewidth = 1, strokecolor = :black)
lines!(ax, x, y; color = (:red, 0.4), linestyle = :dot)
fig
```

## Color from data and a colorbar

Pass numbers as `color` to map them through a colormap. `Colorbar` takes the plot object, never the axis.

```julia
using WGLMakie

x = randn(200)
y = randn(200)
z = x .^ 2 .+ y .^ 2
fig = Figure()
ax = Axis(fig[1, 1])
sc = scatter!(ax, x, y; color = z, colormap = :viridis, markersize = 12)
Colorbar(fig[1, 2], sc; label = "distance²")
fig
```

Colormaps: `:viridis`, `:plasma`, `:inferno`, `:magma`, `:turbo`, `:Blues`, `:Reds`, `:RdBu`, `:balance`. Fix the range with `colorrange = (0, 1)`.

## Bars, histograms and distributions

```julia
using WGLMakie

names = ["Apples", "Pears", "Plums", "Grapes"]
counts = [12, 7, 9, 15]
fig = Figure()
ax = Axis(fig[1, 1]; xticks = (1:4, names), ylabel = "count")
barplot!(ax, 1:4, counts; color = :teal, bar_labels = :y)
fig
```

- horizontal bars: `barplot!(ax, 1:4, counts; direction = :x)` with `yticks = (1:4, names)`
- grouped bars: `barplot!(ax, xs, heights; dodge = groups, color = groups)`; stacked: `stack = groups`
- histogram: `hist!(ax, values; bins = 30, normalization = :pdf, color = :gray)`
- smooth density: `density!(ax, values)`
- box plot and violin of groups: `boxplot!(ax, group_ids, values)`, `violin!(ax, group_ids, values)` where `group_ids` holds one integer per value

```julia
using WGLMakie

values = randn(1000)
fig = Figure()
ax1 = Axis(fig[1, 1]; title = "Histogram")
hist!(ax1, values; bins = 30, color = :gray)
ax2 = Axis(fig[1, 2]; title = "Box plot")
groups = rand(1:3, 300)
boxplot!(ax2, groups, randn(300) .+ groups)
fig
```

## Error bars, bands and reference lines

```julia
using WGLMakie

x = 1:8
y = [2.0, 3.1, 2.7, 4.2, 4.0, 5.1, 5.5, 6.3]
err = fill(0.4, 8)
fig = Figure()
ax = Axis(fig[1, 1])
band!(ax, x, y .- 1, y .+ 1; color = (:blue, 0.2))
errorbars!(ax, x, y, err; whiskerwidth = 10)
scatter!(ax, x, y; color = :black)
hlines!(ax, [4]; color = :red, linestyle = :dash)
vlines!(ax, [2.5]; color = :gray)
ablines!(ax, 1, 0.6; color = :green)
fig
```

- asymmetric errors: `errorbars!(ax, x, y, low, high)`; horizontal: `direction = :x`
- `band!(ax, x, lower, upper)` fills between two curves

## Text and annotations

```julia
using WGLMakie

fig = Figure()
ax = Axis(fig[1, 1])
scatter!(ax, [1, 2, 3], [1, 4, 9])
text!(ax, 2, 4; text = "peak?", align = (:left, :bottom), offset = (5, 5), fontsize = 18)
fig
```

Several labels at once: `text!(ax, xs, ys; text = ["a", "b", "c"])`.

## Heatmaps, contours and images

```julia
using WGLMakie

xs = range(-3, 3; length = 100)
ys = range(-3, 3; length = 80)
zs = [exp(-(x^2 + y^2)) for x in xs, y in ys]
fig = Figure()
ax = Axis(fig[1, 1]; aspect = DataAspect())
hm = heatmap!(ax, xs, ys, zs; colormap = :inferno)
contour!(ax, xs, ys, zs; levels = 6, color = :white)
Colorbar(fig[1, 2], hm)
fig
```

- a matrix alone: `heatmap!(ax, matrix)`; filled contours: `contourf!(ax, xs, ys, zs; levels = 10)`
- the matrix is indexed `zs[i, j]` for `xs[i]`, `ys[j]`
- an image from a color matrix: `image!(ax, [RGBf(i / 50, j / 50, 0.5) for i in 1:50, j in 1:50])`

## Other plot types

- `stairs!(ax, x, y)`, `stem!(ax, x, y)`, `linesegments!(ax, points)`
- `poly!(ax, Point2f[(0, 0), (1, 0), (0.5, 1)]; color = :orange)` fills a polygon
- `arrows2d!(ax, x, y, u, v)` draws arrows from `(x, y)` along `(u, v)`
- `series!(ax, matrix)` draws one line per row
- `pie!(ax, values; color = colors)` in an axis with `aspect = DataAspect()`; hide the axis with `hidedecorations!(ax)` and `hidespines!(ax)`

```julia
using WGLMakie

fig = Figure()
ax = Axis(fig[1, 1]; aspect = DataAspect(), title = "Shares")
pie!(ax, [40, 25, 20, 15]; color = [:tomato, :gold, :teal, :slateblue])
hidedecorations!(ax)
hidespines!(ax)
fig
```

## 3D

Use `Axis3` (axes with labels) or `LScene` (free camera).

```julia
using WGLMakie

xs = range(-2, 2; length = 60)
ys = range(-2, 2; length = 60)
zs = [sin(x) * cos(y) for x in xs, y in ys]
fig = Figure()
ax = Axis3(fig[1, 1]; xlabel = "x", ylabel = "y", zlabel = "z")
surface!(ax, xs, ys, zs; colormap = :viridis)
fig
```

- points in 3D: `scatter!(ax, x, y, z)` or `meshscatter!(ax, x, y, z; markersize = 0.1)`
- `lines!(ax, x, y, z)`, `wireframe!(ax, xs, ys, zs)`, `contour3d!(ax, xs, ys, zs)`
- `volume!(ax, array3d)` renders a 3D array

## Axis settings

Pass attributes to `Axis(...)` or set them later with `ax.attribute = value`.

- text: `title`, `subtitle`, `xlabel`, `ylabel`
- scales: `xscale = log10`, `yscale = log10` (also `log`, `log2`, `sqrt`); the data and limits must be positive
- limits: `limits = (0, 5, nothing, nothing)`, or the functions `xlims!(ax, 0, 5)`, `ylims!(ax, -1, 1)`, `limits!(ax, 0, 5, -1, 1)`
- ticks: `xticks = 0:2:10`, `xticks = ([1, 2, 3], ["low", "mid", "high"])`, `xticklabelrotation = π / 4`, `xtickformat = "{:.1f}"`
- aspect: `aspect = DataAspect()` for equal units, `aspect = AxisAspect(1)` for a square axis
- direction: `yreversed = true`
- grid and decorations: `xgridvisible = false`, `hidedecorations!(ax)`, `hidexdecorations!(ax; grid = false)`, `hidespines!(ax, :t, :r)`

```julia
using WGLMakie

x = 1:6
y = 10.0 .^ x
fig = Figure()
ax = Axis(fig[1, 1]; yscale = log10, xticks = (1:6, ["a", "b", "c", "d", "e", "f"]), title = "Log scale")
scatterlines!(ax, x, y)
ax.xgridvisible = false
fig
```

## Layout: several axes

`fig[row, col]` places axes in a grid. Ranges span cells: `fig[2, 1:2]`. `Label` adds text such as a figure title.

```julia
using WGLMakie

x = range(0, 2π; length = 100)
fig = Figure(size = (800, 600))
Label(fig[0, 1:2], "Four functions"; fontsize = 22, font = :bold)
ax11 = Axis(fig[1, 1]; title = "sin")
ax12 = Axis(fig[1, 2]; title = "cos")
ax21 = Axis(fig[2, 1]; title = "tan")
ax22 = Axis(fig[2, 2]; title = "sinc")
lines!(ax11, x, sin.(x))
lines!(ax12, x, cos.(x))
lines!(ax21, x, clamp.(tan.(x), -5, 5))
lines!(ax22, x, sinc.(x))
linkxaxes!(ax11, ax21)
fig
```

- link limits: `linkxaxes!(ax1, ax2)` (horizontal only), `linkyaxes!(ax1, ax2)` (vertical only), `linkaxes!(ax1, ax2)` (both)
- sizes: `colsize!(fig.layout, 1, Relative(2 / 3))`, `rowsize!(fig.layout, 1, Fixed(200))`, `colgap!(fig.layout, 10)`
- figure size: `Figure(size = (800, 600))`; background: `Figure(backgroundcolor = :gray90)`

## Legends

Give each plot a `label`, then call `axislegend(ax)` (inside the axis) or `Legend(fig[1, 2], ax)` (next to it). Without labels there is nothing to show.

```julia
using WGLMakie

x = 0:0.1:5
fig = Figure()
ax = Axis(fig[1, 1])
lines!(ax, x, x; label = "linear")
lines!(ax, x, x .^ 2 ./ 5; label = "quadratic")
scatter!(ax, x[1:5:end], sqrt.(x[1:5:end]); label = "root", color = :black)
Legend(fig[1, 2], ax, "Growth")
fig
```

- positions for `axislegend`: `position = :lt`, `:rt`, `:lb`, `:rb`, `:ct`, `:cb`
- explicit entries: `Legend(fig[1, 2], [plot1, plot2], ["first", "second"])`

## Colors

- named: `:red`, `"steelblue"`; with transparency: `(:red, 0.5)`; exact: `RGBf(0.2, 0.4, 0.8)`
- the default palette: `Makie.wong_colors()`
- one color per point: `color = values` with `colormap`, or `color = [:red, :green, :blue]`

## Interaction with observables

An `Observable` holds a value; plots that use it update when it changes. `@lift` derives new observables, with `$` marking the inputs.

```julia
using WGLMakie

x = range(0, 10; length = 300)
fig = Figure()
ax = Axis(fig[1, 1])
slider = Slider(fig[2, 1]; range = 0.5:0.1:5, startvalue = 1)
y = @lift(sin.($(slider.value) .* x))
lines!(ax, x, y; color = :seagreen, linewidth = 3)
fig
```

- `slider.value` is the observable of a `Slider`; `lift(f -> sin.(f .* x), slider.value)` does the same as `@lift`
- labelled sliders: `sg = SliderGrid(fig[2, 1], (label = "frequency", range = 0.1:0.1:5, startvalue = 1))`, then `sg.sliders[1].value`
- update a plot's data: plot an `Observable` and set it later: `ys = Observable(sin.(x))`, `lines!(ax, x, ys)`, then `ys[] = cos.(x)`. Calling `lines!` again adds a second line instead.
- set an observable: `obs[] = new_value`; after changing it in place (`obs[] .= 0` or `push!(obs[], 1)`) call `notify(obs)`
- run code on change: `on(obs) do value ... end`

```julia
using WGLMakie

points = Observable(Point2f[(0, 0)])
fig = Figure()
ax = Axis(fig[1, 1]; limits = (-1, 11, -1, 11))
scatter!(ax, points; markersize = 15)
button = Button(fig[2, 1]; label = "Add a point", tellwidth = false)
on(button.clicks) do _
    push!(points[], Point2f(10rand(), 10rand()))
    notify(points)
end
fig
```

- other widgets: `Toggle(fig[2, 1])` with `toggle.active`, `Menu(fig[2, 1]; options = ["a", "b"])` with `menu.selection`, `Textbox(fig[2, 1])` with `textbox.stored_string`
- several observables: `onany((a, b) -> ..., obs_a, obs_b)`

## Themes and fonts

- `Figure(fontsize = 18)`, `Axis(...; titlesize = 20)`
- `set_theme!(theme_dark())`, `theme_minimal()`, `theme_light()`; `set_theme!()` resets
- a theme for one figure: `fig = with_theme(theme_minimal()) do ... end`

## Mistakes to avoid

- `Colorbar(fig[1, 2], ax)` fails: pass the plot, `Colorbar(fig[1, 2], plt)`.
- `axislegend(ax)` fails when no plot has a `label`.
- `lines(ax, ...)` without `!` cannot plot into an existing axis: write `lines!(ax, ...)`.
- There are no functions `histogram`, `bar`, `legend!`, `title!`, `xlabel!` or `colorbar`: use `hist`, `barplot`, `axislegend`, `Axis(...; title = ...)`, `Axis(...; xlabel = ...)` and `Colorbar`.
- Axis settings are attributes of `Axis`, not of plot functions: `Axis(fig[1, 1]; yscale = log10)`, not `lines!(...; yscale = log10)`.
- `Slider(fig[2, 1]; range = ..., startvalue = ...)` is Makie's slider; use its `.value` in `@lift`.
- A log scale needs positive data: start ranges above zero.
