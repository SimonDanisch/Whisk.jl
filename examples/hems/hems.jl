# The HEMS solve as a WebAssembly module: Tulip's interior-point optimizer on the
# week-long dispatch LP of model.jl. The page calls the one entry point, `hems_wasm`,
# on every slider move.
#
# Build with
#
#     Whisk.build("examples/hems/hems.jl", "out"; warmup = "hems_wasm(10, 4, 4, 3, 7, 20)")

using Tulip, SparseArrays, LinearAlgebra

include("model.jl")

"The constraint matrix. It does not depend on the inputs, so it is built once, into the image."
const CONSTRAINTS = sparse(hems_A())

"`[x (NV values); optimized bill; baseline bill; ‖Ax − b‖∞]`, read by the page after each solve."
const RESULT = zeros(Float64, NV + 3)

"""
The week's electricity bill (€) without any optimization: the heat pump follows the
heat demand, the EV charges at full power as soon as it is plugged in, and the grid
covers the rest, at the same tariff as the optimized case.
"""
function baseline_bill(pvkwp::Float64, evkw::Float64, evtarget::Float64)
    cost = 0.0
    ev_remaining = evtarget
    for t in 1:T_H
        hod(t) == 18 && (ev_remaining = evtarget)        # plugged in again every evening
        heat_pump = heat_base(t) / COP
        ev = 0.0
        if ev_home(t) > 0.0 && ev_remaining > 0.0
            ev = min(evkw, ev_remaining / (DT * ETA_EV))
            ev_remaining -= ev * DT * ETA_EV
        end
        grid = load_base(t) + heat_pump + ev - pvkwp * PV_SHAPE[t]
        cost += DT * grid * (grid > 0.0 ? import_price(t) : export_price(t))
    end
    return cost
end

"Solve `min c'x  s.t.  CONSTRAINTS x = b, x ≥ 0` and return the primal solution."
function solve_dispatch(c::Vector{Float64}, b::Vector{Float64})
    model = Tulip.Model{Float64}()
    # Tulip's default factorization for Float64 is CHOLMOD; LDLFactorizations is its
    # pure-Julia alternative.
    model.params.KKT.Backend = Tulip.KKT.TlpLDLFact.Backend()
    model.params.KKT.System = Tulip.KKT.K2()
    model.params.IPM.PRegMin = 1.0e-6
    model.params.IPM.DRegMin = 1.0e-6
    # this problem is optimal after about 50 iterations
    model.params.IPM.IterationsLimit = 60
    Tulip.load_problem!(model.pbdata, "hems", true, c, 0.0, CONSTRAINTS, b, b,
        zeros(NV), fill(Inf, NV), fill("c", MC), fill("x", NV))
    Tulip.optimize!(model)
    return model.solution.x
end

"""
    hems_wasm(capacity, power, pv, heatpump, evpower, evtarget) -> Ptr{Float64}

Optimize the week for a battery of `capacity` kWh and `power` kW, `pv` kWp of solar
panels, a heat pump of `heatpump` kW and an EV charger of `evpower` kW that has to
deliver `evtarget` kWh per day. Returns the address of [`RESULT`](@ref).
"""
Base.@ccallable function hems_wasm(capacity::Int64, power::Int64, pv::Int64,
                                   heatpump::Int64, evpower::Int64, evtarget::Int64)::Ptr{Float64}
    c, b = hems_cb(Float64(capacity), Float64(power), Float64(pv),
                   Float64(heatpump), Float64(evpower), Float64(evtarget))
    x = solve_dispatch(c, b)
    copyto!(RESULT, 1, x, 1, NV)
    RESULT[NV+1] = hems_bill(x)
    RESULT[NV+2] = baseline_bill(Float64(pv), Float64(evpower), Float64(evtarget))
    RESULT[NV+3] = norm(CONSTRAINTS * x - b, Inf)
    return pointer(RESULT)
end
