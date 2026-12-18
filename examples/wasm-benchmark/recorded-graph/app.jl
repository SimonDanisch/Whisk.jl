using Bonito
import WGLMakie

include("model.jl")
Base.include_dependency(joinpath(@__DIR__, "style.css"))
const PAGE_CSS = read(joinpath(@__DIR__, "style.css"), String)

function points(coords)
    return [WGLMakie.Point3f(coords[i], coords[i + 1], coords[i + 2]) for i in 1:3:length(coords)]
end

function plot_scene(positions, size, palette; markersize)
    scene = WGLMakie.Scene(; size, camera = WGLMakie.cam_relative!, backgroundcolor = "#0b1724")
    grid = WGLMakie.Point2f[]
    for x in range(0.08f0, 0.92f0; length = 9)
        push!(grid, WGLMakie.Point2f(x, 0.09f0), WGLMakie.Point2f(x, 0.91f0))
    end
    for y in range(0.09f0, 0.91f0; length = 7)
        push!(grid, WGLMakie.Point2f(0.08f0, y), WGLMakie.Point2f(0.92f0, y))
    end
    WGLMakie.linesegments!(scene, grid; color = "#203143", linewidth = 1)
    plot = WGLMakie.scatter!(scene, map(points, positions);
                             markersize, color = palette, strokewidth = 0)
    return scene, plot
end

function orbit_colors()
    return [begin
        t = Float32(i - 1) / Float32(PlotModel.SAMPLES - 1)
        WGLMakie.RGBAf(0.37f0 + 0.05f0 * t, 0.43f0 + 0.49f0 * t, 0.99f0 - 0.25f0 * t, 0.58f0)
    end for i in 1:PlotModel.SAMPLES]
end

function control(session, symbol, label, slug, values, initial; suffix = "")
    slider = Slider(Int32.(values); value = Int32(initial), id = slug, ariaLabel = label)
    value = DOM.span(initial; class = "value")
    onjs(session, slider.value, Bonito.SetText(value))
    field = DOM.label(
        DOM.span(DOM.span(DOM.span(symbol; class = "symbol"), label; class = "control-name"),
                 DOM.span(value, suffix; class = "reading"); class = "control-label"),
        slider;
        class = "control"
    )
    return slider, field
end

function panel(id, title, plane, scene)
    return DOM.section(
        DOM.div(DOM.h2(title), DOM.span(plane; class = "plane"); class = "panel-heading"),
        DOM.div(scene; id, class = "plot");
        class = "panel"
    )
end

App(; title = "Lorenz attractor") do session
    sigma, sigma_field = control(session, "σ", "Coupling", "sigma", 6:18, 10)
    rho, rho_field = control(session, "ρ", "Driving force", "rho", 22:40, 28)
    azimuth, azimuth_field = control(session, "↻", "View angle", "azimuth", -70:70, 18; suffix = "°")
    trajectory = map(PlotModel.trajectory, map(tuple, sigma.value, rho.value))
    orbit = map(PlotModel.orbit_view, trajectory, azimuth.value)
    phase = map(PlotModel.phase_view, trajectory)
    trace = map(PlotModel.time_view, trajectory)
    peak = map(PlotModel.peak_height, trajectory)

    orbit_scene, orbit_plot = plot_scene(orbit, (760, 418), orbit_colors(); markersize = 2.4)
    phase_scene, phase_plot = plot_scene(phase, (580, 213), WGLMakie.RGBAf(0.61, 0.51, 1, 0.7); markersize = 2.2)
    trace_scene, trace_plot = plot_scene(trace, (580, 213), WGLMakie.RGBAf(0.36, 0.91, 0.75, 0.82); markersize = 2.8)
    peak_value = DOM.output(peak[]; id = "peak")
    onjs(session, peak, Bonito.SetText(peak_value))

    dom = DOM.main(
        DOM.style(PAGE_CSS),
        DOM.header(
            DOM.h1("Lorenz attractor"),
            DOM.p("Change the system’s parameters and rotate the resulting trajectory.");
            class = "masthead"
        ),
        DOM.div(
            panel("orbit", "Trajectory", "Rotated x–z", orbit_scene),
            DOM.aside(
                DOM.h2("Parameters"),
                sigma_field, rho_field, azimuth_field,
                DOM.dl(DOM.div(DOM.dt("Integration steps"), DOM.dd("16,384")),
                       DOM.div(DOM.dt("Peak z"), DOM.dd(peak_value)); class = "metrics");
                class = "panel controls"
            );
            class = "workspace"
        ),
        DOM.div(panel("phase", "Phase portrait", "x–y", phase_scene),
                panel("trace", "Time series", "x(t)", trace_scene); class = "details");
        class = "lab"
    )
    return Bonito.record_states(session, dom; outputs = (
        peak,
        (source = orbit, target = () -> orbit_plot.attributes[:wgl_update_obs][], attribute = "wgl_positions"),
        (source = phase, target = () -> phase_plot.attributes[:wgl_update_obs][], attribute = "wgl_positions"),
        (source = trace, target = () -> trace_plot.attributes[:wgl_update_obs][], attribute = "wgl_positions"),
    ))
end
