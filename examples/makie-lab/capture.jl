# Makie Lab's model for WebGPU: Qwen3.5 with the cheatsheet as its cached system prompt.
# The prompt's state is computed natively (Mantle on Vulkan). The browser's commands are
# recorded on a WebGPU device without a page, once per subgroup width; all graphs share
# one set of weight packs.
#
#     include("examples/makie-lab/cheatsheet.jl")
#     include("examples/makie-lab/capture.jl")
#     MakieLabCapture.capture(out, checkpoint, MakieLabCheatsheet.system_prompt())
#
# needs the root environment's MantleToolbox (DemoApp/web) and Mantle checkouts.
module MakieLabCapture

using Bonito, JSON3, Mantle, SHA
const TOOLBOX = joinpath(dirname(Base.active_project()), "dev", "MantleToolbox")
include(joinpath(TOOLBOX, "DemoApp", "web", "capture.jl"))
include(joinpath(TOOLBOX, "DemoApp", "web", "qwen_demo.jl"))

# What the recording device reports: WebGPU's default limits, buffers as large as a heap,
# and the features and subgroup width of the graphs.
function lab_adapter(subgroup, heap_size)
    adapter = Base.get_extension(Mantle, :MantleWebGPUExt).portable_adapter()
    adapter["features"] = ["shader-f16", "subgroups"]
    for key in ("subgroupMinSize", "subgroupMaxSize", "subgroupSize")
        adapter[key] = subgroup
    end
    for key in ("maxBufferSize", "maxStorageBufferBindingSize")
        adapter["limits"][key] = heap_size
    end
    return adapter
end

function capture_graph(capture, device, native, checkpoint, prefix, context)
    Q = Qwen35Experiment
    model = qwen_web_weights(native, device)
    try
        Mantle.flush!(device)
        session = Q.session(model; capacity=context, kv_type=Float16, attention=:flash, record=false)
        try
            Mantle.flush!(device)
            reset = install_qwen_prefix!(capture, device, session, prefix)
            # Wide plans ingest a partial tile; small tails use exact plans.
            widths = filter(n -> n < context - prefix.tokens, ((128:-16:32)..., (16:-1:2)...))
            padded(n) = n >= 32
            for n in widths
                session.prefills[n] = Q.record_prefill(session, n; record=false, padded=padded(n))
            end
            # The plans can grow a shared scratch allocation: record addresses once all are placed.
            Mantle.record!(session.plan)
            for n in widths
                Mantle.record!(session.prefills[n].plan)
            end
            Mantle.flush!(device)
            decode = capture_qwen_step!(capture, device, session, session.plan,
                                        Mantle.storage(session.token), Int32[32], prefix.tokens)
            batches = map(widths) do n
                exec = session.prefills[n]
                input = fill(Int32(32), n)
                padded(n) && push!(input, Int32(n))
                return capture_qwen_step!(capture, device, session, exec.plan, Mantle.storage(exec.tokens),
                                          input, prefix.tokens)
            end
            mark = length(capture.steps) + 1
            push!(capture.steps, (; name="text", args=nothing))
            step = append_qwen_step!(capture, decode)
            prefill = map((n, batch) -> (; tokens=n, padded=padded(n), append_qwen_step!(capture, batch)...),
                          widths, batches)
            capture.steps[mark] = (; name="text", args=(;
                step..., reset, prefill, context, prefix_tokens=prefix.tokens,
                eos=Int(model.config.eos_token_id),
                tokenizer=asset(capture, read(joinpath(checkpoint, "tokenizer.json")), "json")))
        finally
            close(session)
        end
    finally
        close(model)
    end
end

"""
Write `qwen.json` (64-lane subgroups), one graph per other subgroup width with
`adapter-variants.json`, the store, and the weight packs `qwen-weights-*.bin` for
`weights_url`. `answer_tokens` is the context left after the system prompt.
"""
function capture(root, checkpoint, system_prompt; subgroups=(64, 32, 128), answer_tokens=2048,
                 heap_size=1 << 30, heaps=3, weights_url="./", native_device="radeon")
    Q = Qwen35Experiment
    mkpath(joinpath(root, "store"))
    native = Q.loadmodel(checkpoint; quantize=:q4k, device=Mantle.Device(native_device))
    pack = WeightPack(root, rstrip(weights_url, '/') * "/", "qwen", nothing, 0)
    ranges = Dict{String,NamedTuple}()
    variants = []
    try
        tokens = length(QwenText.encode(QwenText.Tokenizer(checkpoint),
            "<|im_start|>system\n" * strip(system_prompt) * "<|im_end|>\n"))
        context = cld(tokens + answer_tokens, 256) * 256
        prefix = qwen_system_prefix(native, checkpoint, system_prompt, context)
        for subgroup in subgroups
            filename = subgroup == first(subgroups) ? "qwen.json" : "qwen-sg$subgroup.json"
            capture = Capture(root; weight_ranges=ranges, external_buffer=pack)
            device = Mantle.webgpudevice(Bonito.Session(); memory=heaps * heap_size, max_heap_size=heap_size,
                portable_compute=true, record_call=capture, page=false, adapter=lab_adapter(subgroup, heap_size))
            try
                capture_graph(capture, device, native, checkpoint, prefix, context)
                Mantle.waitidle(device)
                save_capture(capture, device, filename; requirements=(; subgroup), portable_compute=true)
            finally
                Mantle.retire!(device)
            end
            @info "Captured Makie Lab's model" filename subgroup context prefix_tokens=prefix.tokens steps=length(capture.steps)
            subgroup == first(subgroups) || push!(variants, (; subgroup, file=filename))
        end
    finally
        close(pack)
        close(native)
    end
    write(joinpath(root, "adapter-variants.json"), JSON3.write(variants))
    cp(joinpath(checkpoint, "LICENSE"), joinpath(root, "qwen-license.txt"); force=true)
    return root
end

end
