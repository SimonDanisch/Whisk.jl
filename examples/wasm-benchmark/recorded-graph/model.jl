module PlotModel

const SAMPLES = 16_384
const TRACE_SAMPLES = 1_024

@inline function lorenz(x, y, z, sigma, rho)
    return (sigma * (y - x), x * (rho - z) - y, x * y - (8f0 / 3f0) * z)
end

function trajectory((sigma, rho))
    data = Vector{Float32}(undef, 3 * SAMPLES)
    sigma, rho = Float32(sigma), Float32(rho)
    x, y, z = 1f0, 1f0, 1f0
    dt = 0.006f0
    half = dt * 0.5f0
    sixth = dt / 6f0
    @inbounds for i in -499:SAMPLES
        dx1, dy1, dz1 = lorenz(x, y, z, sigma, rho)
        dx2, dy2, dz2 = lorenz(x + half * dx1, y + half * dy1, z + half * dz1, sigma, rho)
        dx3, dy3, dz3 = lorenz(x + half * dx2, y + half * dy2, z + half * dz2, sigma, rho)
        dx4, dy4, dz4 = lorenz(x + dt * dx3, y + dt * dy3, z + dt * dz3, sigma, rho)
        x += sixth * (dx1 + 2f0 * (dx2 + dx3) + dx4)
        y += sixth * (dy1 + 2f0 * (dy2 + dy3) + dy4)
        z += sixth * (dz1 + 2f0 * (dz2 + dz3) + dz4)
        if i > 0
            offset = 3 * (i - 1)
            data[offset + 1] = x
            data[offset + 2] = y
            data[offset + 3] = z
        end
    end
    return data
end

function orbit_view(data, azimuth)
    view = Vector{Float32}(undef, length(data))
    angle = Float32(azimuth) * (Float32(pi) / 180f0)
    c, s = cos(angle), sin(angle)
    extent = 26f0
    @inbounds for offset in 0:3:length(data)-3
        x, y, z = data[offset + 1], data[offset + 2], data[offset + 3]
        horizontal = c * x - s * y
        vertical = z - 25f0 + 0.32f0 * (s * x + c * y)
        view[offset + 1] = horizontal
        view[offset + 2] = vertical
        view[offset + 3] = 0f0
        extent = max(extent, abs(horizontal), abs(vertical))
    end
    scale = 0.40f0 / extent
    @inbounds for offset in 0:3:length(view)-3
        view[offset + 1] = 0.50f0 + scale * view[offset + 1]
        view[offset + 2] = 0.49f0 + scale * view[offset + 2]
    end
    return view
end

function phase_view(data)
    view = Vector{Float32}(undef, 3 * (SAMPLES ÷ 4))
    @inbounds for i in 0:(SAMPLES ÷ 4)-1
        view[3i + 1] = 0.50f0 + data[12i + 1] / 65f0
        view[3i + 2] = 0.50f0 + data[12i + 2] / 84f0
        view[3i + 3] = 0f0
    end
    return view
end

function time_view(data)
    view = Vector{Float32}(undef, 3 * TRACE_SAMPLES)
    start = 3 * (SAMPLES - TRACE_SAMPLES)
    @inbounds for i in 0:TRACE_SAMPLES-1
        view[3i + 1] = 0.08f0 + 0.84f0 * Float32(i) / Float32(TRACE_SAMPLES - 1)
        view[3i + 2] = 0.50f0 + data[start + 3i + 1] / 58f0
        view[3i + 3] = 0f0
    end
    return view
end

function peak_height(data)
    highest = 0f0
    @inbounds for i in 3:3:length(data)
        highest = max(highest, data[i])
    end
    return round(Int32, highest)
end

end
