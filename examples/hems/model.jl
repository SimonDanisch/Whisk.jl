# Home energy management as a linear program: dispatch of a battery, a heat pump and an
# EV charger over one week of hourly steps, against real day-ahead prices.
#
# The constraint matrix depends only on the fixed efficiencies; the six user inputs
# (battery size and power, PV size, heat-pump power, EV charger power and daily EV
# energy) change the objective `c` and the right-hand side `b`.

const NDAYS = 7            # optimise a full week in one shot
const T_H = 24 * NDAYS    # 168 hourly steps
const DT  = 1.0           # 1-hour steps
const ETA = 0.95          # battery round-trip-ish
const COP = 3.2           # heat-pump coefficient of performance
const ETA_EV = 0.95

# Real Dutch day-ahead spot price, Jun 1–7 2025 (a summer week — note the deeply negative midday
# prices from PV surplus), hourly, €/kWh, excl. taxes. Source: jeroen-punt.nl 2025 dataset.
const SPOT = [
 0.0984,0.0852,0.0866,0.0806,0.0785,0.0707,0.0374,0.0130,0.0024,-0.0000,-0.0006,-0.0021,-0.0055,-0.0129,-0.0204,-0.0156,-0.0060,-0.0009,0.0170,0.0718,0.0897,0.1149,0.1020,0.0835,
 0.0753,0.0700,0.0717,0.0737,0.0766,0.0826,0.1051,0.1239,0.1054,0.0826,0.0542,0.0332,0.0200,0.0128,0.0110,0.0198,0.0483,0.0720,0.0868,0.1097,0.1894,0.2393,0.1431,0.1064,
 0.1007,0.0960,0.0940,0.0854,0.0816,0.0918,0.1123,0.1012,0.0774,0.0322,0.0000,-0.0020,-0.0020,-0.0030,-0.0100,-0.0050,-0.0020,0.0001,0.0699,0.0949,0.1238,0.1056,0.1040,
 0.0934,0.0713,0.0628,0.0609,0.0613,0.0641,0.0752,0.1083,0.1158,0.1124,0.1029,0.0707,0.0450,0.0200,0.0097,0.0160,0.0346,0.0469,0.0731,0.0950,0.1080,0.1376,0.1360,0.1179,
 0.1005,0.0958,0.0860,0.0805,0.0798,0.0806,0.0810,0.1138,0.1168,0.1128,0.0922,0.0650,0.0450,0.0211,0.0110,0.0076,0.0199,0.0575,0.0730,0.0944,0.1071,0.1262,0.1204,0.1034,
 0.0819,0.0702,0.0583,0.0599,0.0553,0.0481,0.0545,0.0642,0.0690,0.0566,0.0041,-0.0000,-0.0002,-0.0020,-0.0039,-0.0042,-0.0037,-0.0000,0.0010,0.0463,0.0828,0.1110,0.1293,0.1277,
 0.1034,0.1005,0.0946,0.0877,0.0940,0.0948,0.0945,0.0950,0.0987,0.0904,0.0752,0.0340,0.0094,0.0012,-0.0000,-0.0000,-0.0000,-0.0006,0.0232,0.0650,0.0820,0.1265,0.1280,0.1116,0.0820]
# NL 2025 consumer tariff (Tibber): import = (spot + procurement + energy tax)·(1+VAT); export = spot.
const PROCUREMENT = 0.0248     # €/kWh supplier markup
const ENERGY_TAX  = 0.0916     # €/kWh energiebelasting
const VAT         = 0.21       # 21% BTW
const SELL_BACK   = 0.0        # €/kWh export credit above spot
const CYCLE_PEN   = 0.005      # €/kWh battery throughput — anti-oscillation (battery degradation proxy)
@inline import_price(t) = (SPOT[t] + PROCUREMENT + ENERGY_TAX) * (1.0 + VAT)   # €/kWh consumer import
@inline export_price(t) = SPOT[t] + SELL_BACK                                  # €/kWh export revenue

hod(t) = mod(t - 1, 24)        # hour of day 0..23 (profiles repeat daily)
day(t) = div(t - 1, 24) + 1    # day index 1..NDAYS
load_base(t)  = 0.3 + 0.9*exp(-((hod(t)-7.5)/1.6)^2) + 1.4*exp(-((hod(t)-19)/2.2)^2)                # kW elec
heat_base(t)  = 0.6 + 1.4*exp(-((hod(t)-7)/2.0)^2) + 1.8*exp(-((hod(t)-20)/2.6)^2)                  # kW thermal demand
ev_home(t)    = (hod(t) < 7 || hod(t) >= 18) ? 1.0 : 0.0                                            # plugged in overnight
price_base(t) = SPOT[t]                                                                             # €/kWh spot
# PV split into East- (morning) and West- (afternoon) facing arrays, with per-day irradiance
# (cloudy days), so the "Solar PV breakdown" plot has structure. Per kWp installed.
const PV_DAY = [1.0, 0.95, 0.55, 1.0, 0.5, 0.9, 0.65]   # daily clear-sky fraction (weather)
pv_east0(t) = max(0.0, sinpi((hod(t) - 3.5) / 13))     # peaks ~10:00
pv_west0(t) = max(0.0, sinpi((hod(t) - 8.5) / 13))     # peaks ~15:00
const PV_EAST  = Float64[0.5 * PV_DAY[day(t)] * pv_east0(t) for t in 1:T_H]
const PV_WEST  = Float64[0.5 * PV_DAY[day(t)] * pv_west0(t) for t in 1:T_H]
const PV_SHAPE = PV_EAST .+ PV_WEST                    # total PV per kWp (used in the balance)
const IMPORT_PRICE = Float64[import_price(t) for t in 1:T_H]

# ── variable layout: 16 length-T groups ──
# 1 pch 2 pdis 3 pimp 4 pexp 5 php 6 pev | 7 Eb 8 Q | 9 sE 10 sCh 11 sDis 12 sHp 13 sQ 14 sEv | 15 pbk 16 Eev
# 15 pbk = resistive backup heater (grid→heat COP 1) keeps the thermal balance always feasible.
# 16 Eev = cumulative EV energy within the day (resets at each day start) — a SPARSE chain, so the
# per-day charge target `Eev[day-end] = target` is one nonzero instead of a dense 24-term sum row
# (dense rows wreck the sparse LDL factorization).
@inline gi(g, t) = (g - 1) * T_H + t
const NV = 16 * T_H
# balance(T) battSoC(T) thermal(T) sE(T) sCh(T) sDis(T) sHp(T) sQ(T) sEv(T) EVchain(T) + EV-target(NDAYS)
const MC = 10 * T_H + NDAYS

# Fixed structure A (only η/COP/dt — NOT the slider values). Battery + heat SoC run continuously
# across the whole week; the EV re-charges to its target each day.
function hems_A()
    T = T_H; A = zeros(MC, NV); r = 0
    for t in 1:T   # balance: pimp - pexp - pch + pdis - php - pev - pbk = load - PV
        r += 1
        A[r, gi(3,t)] = 1.0;  A[r, gi(4,t)] = -1.0
        A[r, gi(1,t)] = -1.0; A[r, gi(2,t)] = 1.0
        A[r, gi(5,t)] = -1.0; A[r, gi(6,t)] = -1.0; A[r, gi(15,t)] = -1.0
    end
    for t in 1:T   # battery SoC (continuous over the week)
        r += 1; A[r, gi(7,t)] = 1.0; t > 1 && (A[r, gi(7,t-1)] = -1.0)
        A[r, gi(1,t)] = -DT*ETA; A[r, gi(2,t)] = DT/ETA
    end
    for t in 1:T   # thermal buffer (continuous): Q[t]-Q[t-1] - dt*COP*php - dt*pbk = -dt*heat
        r += 1; A[r, gi(8,t)] = 1.0; t > 1 && (A[r, gi(8,t-1)] = -1.0)
        A[r, gi(5,t)] = -DT*COP; A[r, gi(15,t)] = -DT
    end
    for t in 1:T; r += 1; A[r, gi(7,t)] = 1.0; A[r, gi(9,t)]  = 1.0; end   # Eb + sE  = Emax
    for t in 1:T; r += 1; A[r, gi(1,t)] = 1.0; A[r, gi(10,t)] = 1.0; end   # pch + sCh = Pmax
    for t in 1:T; r += 1; A[r, gi(2,t)] = 1.0; A[r, gi(11,t)] = 1.0; end   # pdis + sDis = Pmax
    for t in 1:T; r += 1; A[r, gi(5,t)] = 1.0; A[r, gi(12,t)] = 1.0; end   # php + sHp = Phpmax
    for t in 1:T; r += 1; A[r, gi(8,t)] = 1.0; A[r, gi(13,t)] = 1.0; end   # Q + sQ = Qmax
    for t in 1:T; r += 1; A[r, gi(6,t)] = 1.0; A[r, gi(14,t)] = 1.0; end   # pev + sEv = Pevmax[t]
    for t in 1:T   # EV energy chain (resets daily): Eev[t] - Eev[t-1](unless day start) - dt·η·pev = 0
        r += 1; A[r, gi(16,t)] = 1.0; A[r, gi(6,t)] = -DT*ETA_EV; hod(t) != 0 && (A[r, gi(16,t-1)] = -1.0)
    end
    for d in 1:NDAYS; r += 1; A[r, gi(16, d*24)] = 1.0; end                # Eev at each day-end = target
    A
end

# Slider-dependent c (prices) and b (bounds + profiles).
function hems_cb(Emax::Float64, Pmax::Float64, pvkwp::Float64, Phpmax::Float64, Pevmax::Float64, Etarget::Float64)
    T = T_H; c = zeros(NV); b = zeros(MC)
    for t in 1:T
        c[gi(3,t)] =  DT * import_price(t)       # grid import cost
        c[gi(4,t)] = -DT * export_price(t)       # export revenue
        c[gi(1,t)] =  CYCLE_PEN * DT             # battery cycling penalty (charge)
        c[gi(2,t)] =  CYCLE_PEN * DT             # battery cycling penalty (discharge)
    end
    r = 0
    for t in 1:T; r += 1; b[r] = load_base(t) - pvkwp*PV_SHAPE[t]; end       # balance
    for t in 1:T; r += 1; b[r] = (t==1 ? Emax/2 : 0.0); end                 # battery SoC (start half-full, once)
    for t in 1:T; r += 1; b[r] = (t==1 ? 4.0 : 0.0) - DT*heat_base(t); end  # thermal (start 4 kWh, once)
    for t in 1:T; r += 1; b[r] = Emax; end
    for t in 1:T; r += 1; b[r] = Pmax; end
    for t in 1:T; r += 1; b[r] = Pmax; end
    for t in 1:T; r += 1; b[r] = Phpmax; end
    for t in 1:T; r += 1; b[r] = 12.0; end                                  # thermal buffer size (kWh)
    for t in 1:T; r += 1; b[r] = Pevmax * ev_home(t); end                   # EV power only when plugged
    for t in 1:T; r += 1; b[r] = 0.0; end                                   # EV chain RHS
    # per-day EV target, capped at what's chargeable that day (Pevmax × plugged-in hours per day)
    evhrs = 0.0; for h in 1:24; evhrs += ev_home(h); end
    for d in 1:NDAYS; r += 1; b[r] = min(Etarget, DT * ETA_EV * Pevmax * evhrs); end
    c, b
end

# true weekly electricity bill (€): grid import cost − export revenue only (excludes the cycling
# penalty, which is a modelling device, not a real charge). This is what the demo reports.
hems_bill(x::Vector{Float64}) = (s=0.0; @inbounds for t in 1:T_H
        s += DT * (import_price(t)*x[gi(3,t)] - export_price(t)*x[gi(4,t)]); end; s)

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
