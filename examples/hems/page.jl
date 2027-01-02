# The HEMS demo as one self-contained HTML page: six WGLMakie panels whose curves are
# recomputed in the browser, by the Tulip solve of hems.jl compiled to WebAssembly,
# every time a slider moves.
#
#     include("examples/hems/page.jl")
#     write_page("hems.html")
#
# The page needs no server and no Julia: the wasm module, the loader (js/whisk.mjs)
# and the plots are all part of the file.

using Bonito, WGLMakie, Whisk
using WGLMakie.Makie: Figure, Axis, lines!, axislegend, Point2f

include("hems.jl")

"What the page controls: slider id, label, range, default and unit, in `hems_wasm`'s argument order."
const CONTROLS = (
    (id = "capacity", label = "Battery", range = 2:14, default = 10, unit = "kWh"),
    (id = "power", label = "Batt power", range = 1:8, default = 4, unit = "kW"),
    (id = "pv", label = "Solar PV", range = 0:8, default = 4, unit = "kWp"),
    (id = "heatpump", label = "Heat pump", range = 1:5, default = 3, unit = "kW"),
    (id = "evpower", label = "EV power", range = 0:11, default = 7, unit = "kW"),
    (id = "evtarget", label = "EV/day", range = 0:30, default = 20, unit = "kWh"),
)

const THEME = (background = "#13141b", panel = "#1c1e27", text = "#e8eaf0", grid = "#ffffff14", muted = "#9aa1b0")

"The width of a panel: what the page's column leaves inside a card at full width."
const PANEL_WIDTH = 998

"One point per hour, at `x = 0, 1, …` hours into the week."
hourly(values) = Point2f[Point2f(t - 1, values[t]) for t in 1:T_H]

"A figure with one axis over the week, in the page's dark style."
function panel(title, ylabel, lo, hi; showx = false)
    days = ([24.0 * (d - 1) for d in 1:NDAYS], ["Jun $d" for d in 1:NDAYS])
    figure = Figure(size = (PANEL_WIDTH, 168); backgroundcolor = THEME.background, figure_padding = (10, 14, 4, 6))
    axis = Axis(figure[1, 1]; title, ylabel, limits = (0, T_H - 1, lo, hi), xticks = days,
        backgroundcolor = THEME.panel, titlecolor = THEME.text, titlesize = 14, titlealign = :left,
        titlefont = :bold, ylabelcolor = THEME.muted, ylabelsize = 12,
        xticklabelcolor = THEME.muted, yticklabelcolor = THEME.muted, xticklabelsize = 11,
        yticklabelsize = 11, xticklabelsvisible = showx, xgridcolor = THEME.grid,
        ygridcolor = THEME.grid, leftspinecolor = THEME.grid, bottomspinecolor = THEME.grid,
        topspinevisible = false, rightspinevisible = false, xtickcolor = THEME.grid,
        ytickcolor = THEME.grid, xticksize = 3, yticksize = 3)
    return figure, axis
end

legend!(axis) = axislegend(axis; position = :lt, framevisible = false, labelcolor = THEME.text,
                           labelsize = 10, patchsize = (14, 3), padding = (4, 4, 2, 2))

"The series the page draws from a solution `x`, as the browser recomputes them."
function series(x::AbstractVector{Float64}, pv::Real)
    g(group) = [x[gi(group, t)] for t in 1:T_H]
    bill = cumsum(DT .* (IMPORT_PRICE .* g(3) .- [export_price(t) for t in 1:T_H] .* g(4)))
    return (cost = bill, grid = g(3) .- g(4), battery = g(1) .- g(2), charge = g(7), heat = g(8),
            pv_east = pv .* PV_EAST, pv_west = pv .* PV_WEST, pv_total = pv .* PV_SHAPE)
end

function control(spec)
    # the page's script finds the slider and the value display by their element type
    slider = DOM.input(type = "range", min = first(spec.range), max = last(spec.range), value = spec.default,
                       ariaLabel = spec.label,
                       style = "flex:1 1 auto;min-width:0;accent-color:#3b82f6")
    value = DOM.b(string(spec.default))
    row = DOM.div(
        DOM.span(spec.label; style = "flex:0 0 82px;color:#cdd2da;font-weight:600;font-size:12.5px"),
        slider,
        DOM.span(value, " ", spec.unit;
                 style = "flex:0 0 58px;color:#f0c040;font-weight:700;text-align:right;font-size:12.5px");
        style = "display:flex;align-items:center;gap:9px;margin:6px 0")
    return (; row)
end

card(figure) = DOM.div(figure; style = "background:$(THEME.panel);border-radius:10px;padding:2px 6px;" *
    "border:1px solid $(THEME.grid);box-sizing:border-box;margin-top:9px")

"""
    hems_page(wasm) -> Bonito.App

The demo page around the module `wasm` (the bytes of hems.jl as built by `Whisk.build`).
The curves shown before the first solve in the browser come from the same code run
natively here.
"""
function hems_page(wasm::Vector{UInt8})
    defaults = [spec.default for spec in CONTROLS]
    solution = copy(unsafe_wrap(Array, hems_wasm(defaults...), NV + 3))
    initial = series(solution[1:NV], defaults[3])
    return App(title = "Home Energy Management in WebAssembly") do session
        controls = map(control, CONTROLS)

        price_figure, price_axis = panel("Electricity price (real NL day-ahead, Jun 1–7 2025)", "€/kWh", -0.05, 0.60)
        lines!(price_axis, hourly(IMPORT_PRICE); color = "#ef5466", linewidth = 2, label = "consumer import")
        lines!(price_axis, hourly([export_price(t) for t in 1:T_H]); color = "#37d39b", linewidth = 1.5,
               linestyle = :dash, label = "spot / export")
        legend!(price_axis)

        cost_figure, cost_axis = panel("Cumulative cost", "€", -6, 40)
        cost = lines!(cost_axis, hourly(initial.cost); color = "#a78bfa", linewidth = 2.5)

        grid_figure, grid_axis = panel("Net grid power", "kW", -8, 8)
        grid = lines!(grid_axis, hourly(initial.grid); color = "#ef5466", linewidth = 1.8, label = "↑import ↓export")
        legend!(grid_axis)

        battery_figure, battery_axis = panel("Battery power", "kW", -9, 9)
        lines!(battery_axis, hourly(load_base.(1:T_H)); color = "#8b93a7", linewidth = 1, label = "base load")
        battery = lines!(battery_axis, hourly(initial.battery); color = "#48a3ff", linewidth = 1.8,
                         label = "↑charge ↓discharge")
        legend!(battery_axis)

        charge_figure, charge_axis = panel("State of charge", "kWh", 0, 15)
        charge = lines!(charge_axis, hourly(initial.charge); color = "#48a3ff", linewidth = 2.2, label = "battery")
        heat = lines!(charge_axis, hourly(initial.heat); color = "#c07cff", linewidth = 1.6, label = "heat buffer")
        legend!(charge_axis)

        pv_figure, pv_axis = panel("Solar PV (East + West arrays)", "kW", 0, 7; showx = true)
        pv_total = lines!(pv_axis, hourly(initial.pv_total); color = "#f5b942", linewidth = 2, label = "total")
        pv_west = lines!(pv_axis, hourly(initial.pv_west); color = "#e2732b", linewidth = 1.4, label = "west")
        pv_east = lines!(pv_axis, hourly(initial.pv_east); color = "#ffd24d", linewidth = 1.4, label = "east")
        legend!(pv_axis)

        control_panel = DOM.div((c.row for c in controls)...;
            style = "display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:0 26px;" *
                    "background:$(THEME.panel);border-radius:12px;padding:8px 18px;border:1px solid $(THEME.grid)")
        warning = DOM.div("⚠ this configuration did not converge; showing the last valid result";
            style = "display:none;color:#f0c040;background:#3a2f12;border:1px solid #f0c04044;" *
                    "border-radius:8px;padding:5px 12px;margin-top:9px;font-size:12px;font-weight:600")
        status = DOM.span("starting Julia…"; id = "hems-status", role = "status",
                          style = "color:$(THEME.muted);font-size:12px")

        driver = js"""
        (async () => {
            const T = $(T_H), NV = $(NV);
            const importPrice = $(IMPORT_PRICE), exportPrice = $([export_price(t) for t in 1:T_H]);
            const pvEast = $(PV_EAST), pvWest = $(PV_WEST);
            const controls = $(control_panel);
            const sliders = [...controls.querySelectorAll("input")], values = [...controls.querySelectorAll("b")];
            const warning = $(warning), status = $(status);

            // the loader is an ES module; the page carries its source
            const loader = URL.createObjectURL(new Blob([$(WHISK_LOADER)], { type: "text/javascript" }));
            const { JuliaWorker } = await import(loader);
            const julia = new JuliaWorker($(wasm));
            const solve = julia.latest("hems_wasm", { array: Float64Array, length: NV + 3 });

            const plots = {};
            for (const [name, meshes] of Object.entries({
                cost: $(cost), grid: $(grid), battery: $(battery), charge: $(charge), heat: $(heat),
                pvTotal: $(pv_total), pvWest: $(pv_west), pvEast: $(pv_east) }))
                plots[name] = (await meshes)[0].plot_object;
            const draw = (name, value) => {
                const points = new Float32Array(2 * T);
                for (let t = 0; t < T; t++) { points[2 * t] = t; points[2 * t + 1] = value(t); }
                plots[name].update([["positions_transformed_f32c", points]]);
            };

            const inputs = () => sliders.map((slider) => parseInt(slider.value));
            // x holds 16 groups of T values: 1 charge, 2 discharge, 3 import, 4 export, 7 battery
            // energy, 8 heat buffer; then the bill, the baseline bill and the residual
            const show = (started, pv) => (x) => {
                const group = (index) => (t) => x[(index - 1) * T + t];
                const converged = x[NV + 2] < 1e-3;
                warning.style.display = converged ? "none" : "block";
                if (!converged) return;
                let bill = 0;
                draw("cost", (t) => (bill += importPrice[t] * x[2 * T + t] - exportPrice[t] * x[3 * T + t]));
                draw("grid", (t) => group(3)(t) - group(4)(t));
                draw("battery", (t) => group(1)(t) - group(2)(t));
                draw("charge", group(7));
                draw("heat", group(8));
                status.textContent = `solved in ${(performance.now() - started).toFixed(0)} ms · ` +
                    `week's bill € ${x[NV].toFixed(2)} (unoptimised € ${x[NV + 1].toFixed(2)})`;
            };
            const update = () => {
                const current = inputs();
                current.forEach((value, index) => { values[index].textContent = value; });
                const pv = current[2];
                draw("pvEast", (t) => pv * pvEast[t]);
                draw("pvWest", (t) => pv * pvWest[t]);
                draw("pvTotal", (t) => pv * (pvEast[t] + pvWest[t]));
                solve(current.map(BigInt), show(performance.now(), pv),
                      (error) => { status.textContent = String(error); });
            };
            await julia.ready;
            sliders.forEach((slider) => slider.addEventListener("input", update));
            update();
        })();
        """

        DOM.div(
            DOM.style("html,body{margin:0;background:#0d0e12} canvas{width:100% !important;height:auto !important;display:block} input[type=range]{width:100%}"),
            DOM.h1("⚡ Home Energy Management — a week, optimised live";
                style = "color:$(THEME.text);font-weight:800;margin:0 0 2px;font-size:clamp(20px,4.5vw,28px)"),
            DOM.p("Battery, heat-pump and EV dispatch over 7 days of real Dutch day-ahead prices: a linear " *
                  "program with $(NV) variables, solved by Tulip.jl. The solver is plain Julia code compiled to " *
                  "WebAssembly by Whisk, and runs in your browser on every slider move.";
                style = "color:$(THEME.muted);margin:0 0 6px;font-size:12.5px;line-height:1.45"),
            DOM.div(status; style = "margin:0 0 10px"),
            control_panel,
            warning,
            # On a narrow screen the plots keep a width they can be read at, and are moved
            # sideways together: they share their time axis.
            DOM.div(DOM.div(card(price_figure), card(cost_figure), card(grid_figure), card(battery_figure),
                            card(charge_figure), card(pv_figure); style = "min-width:620px");
                    style = "overflow-x:auto"),
            DOM.p(DOM.a("All Whisk demos"; href = "https://simondanisch.github.io/Whisk.jl/", style = "color:#8de8d4");
                  style = "margin:14px 0 0;font-size:12.5px"),
            driver;
            style = "width:100%;max-width:1040px;margin:0 auto;padding:16px 14px;box-sizing:border-box;font-family:system-ui")
    end
end

"The source of Whisk's JavaScript loader."
const WHISK_LOADER = read(joinpath(pkgdir(Whisk), "js", "whisk.mjs"), String)

"""
    write_page(output; builddir = mktempdir()) -> output

Compile hems.jl to WebAssembly and write the demo page to the HTML file `output`.
"""
function write_page(output::AbstractString; builddir::AbstractString = mktempdir())
    wasm = Whisk.build(joinpath(@__DIR__, "hems.jl"), builddir; exports = ["hems_wasm"],
                       warmup = "hems_wasm($(join((spec.default for spec in CONTROLS), ", ")))")
    WGLMakie.activate!(px_per_unit = 2.0)
    # the page's data, the module included, is stored compressed
    session = Session(Bonito.NoConnection(); asset_server = Bonito.NoServer(), compression_enabled = true)
    try
        Bonito.export_static(output, hems_page(read(wasm)); session)
    finally
        close(session)
    end
    return output
end
