# RayMakie in your browser

[Makie](https://docs.makie.org) figures, drawn by RayMakie on the GPU of this page through
WebGPU. Plots are rasterized and scenes are ray traced, by the same Julia code and in the
same figure. Julia runs in this tab, compiled to WebAssembly by
[Whisk](https://github.com/SimonDanisch/Whisk.jl); no server takes part.

```julia (editor=false, logging=false, output=false)
using RayMakie, Hikari, GeometryBasics
import Makie
using Makie: Figure, Axis, LScene, Scene, lines!, scatter!, heatmap!, contour!, mesh!, surface!, RGBf

"Show `figure` in the page, drawn by RayMakie on the page's GPU."
shown(figure; options...) = RayMakie.WithConfig(figure; options...)
nothing
```

## Plots, rasterized

An ordinary Makie figure: lines, markers, a heatmap with contours, and the text of the
axes. RayMakie rasterizes all of it on the GPU.

```julia (editor=true, logging=false, output=true)
figure = Figure(size = (900, 420))
xs = range(0, 4pi; length = 300)
left = Axis(figure[1, 1]; title = "damped waves", xlabel = "t")
for (k, color) in enumerate((:tomato, :steelblue, :seagreen))
    lines!(left, xs, exp.(-xs ./ (3k)) .* sin.(k .* xs); color, linewidth = 3)
end
scatter!(left, xs[1:15:end], exp.(-xs[1:15:end] ./ 3) .* sin.(xs[1:15:end]); color = :black, markersize = 9)
right = Axis(figure[1, 2]; title = "a field", aspect = Makie.DataAspect())
grid = range(-2, 2; length = 120)
field = [sin(3x) * cos(3y) * exp(-(x^2 + y^2) / 3) for x in grid, y in grid]
heatmap!(right, grid, grid, field; colormap = :viridis)
contour!(right, grid, grid, field; color = :white, linewidth = 1.5, levels = 8)
shown(figure)
```

## A scene, ray traced

Eight materials under a sky: glass, gold, silver, copper, car paint, coated plastic and
two diffuse ones. The picture gets cleaner while you watch, one sample per frame. Drag
to look around.

```julia (editor=true, logging=false, output=true)
lights = [Makie.SunSkyLight(Vec3f(0.4, -0.3, 0.7); intensity = 1.0f0, turbidity = 3.0f0, ground_enabled = false)]
scene = Scene(; size = (900, 520), lights, ambient = RGBf(0.02, 0.02, 0.02))
Makie.cam3d!(scene)
materials = [
    Hikari.Glass(ior = 1.5)  Hikari.Gold()  Hikari.Silver(roughness = 0.02)  Hikari.Copper(roughness = 0.08);
    Hikari.CoatedConductor(interface_roughness = 0.08, reflectance = (0.85, 0.1, 0.1), conductor_roughness = 0.01)  Hikari.CoatedDiffuse(reflectance = (0.1, 0.2, 0.7), roughness = 0.05)  Hikari.Plastic(color = (0.9, 0.9, 0.9), roughness = 0.15)  Hikari.Diffuse(color = (0.8, 0.45, 0.2))
]
mesh!(scene, Rect3f(Vec3f(-60, -60, -0.001), Vec3f(120, 120, 0.001)); material = Hikari.Plastic(color = (0.64, 0.64, 0.64), roughness = 0.2))
for row in axes(materials, 1), column in axes(materials, 2)
    center = Point3f((column - 2.5) * 0.7, (row - 1.5) * 0.7, 0.25)
    mesh!(scene, Sphere(center, 0.25f0); material = materials[row, column])
end
camera = Makie.cameracontrols(scene)
camera.eyeposition[] = Vec3f(0, -3.0, 2.0); camera.lookat[] = Vec3f(0, 0.1, 0.1); camera.upvector[] = Vec3f(0, 0, 1); camera.fov[] = 36
Makie.update_cam!(scene, camera)
shown(scene; exposure = 0.6f0, tonemap = :aces, gamma = 2.2f0, max_depth = 5)
```
