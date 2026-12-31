using Whisk.RecordedRuntime: RecordedState, RecordedStep, graph_entries, slot, slot_index

# The host exporter walks Bonito's graph once. The result holds only the typed
# value slots and functions that the compiled code needs.
struct RecordedGraph
    slots::IdDict{Bonito.Observable,Any}
    visiting::Base.IdSet{Bonito.Observable}
    steps::Vector{Any}
end
RecordedGraph() = RecordedGraph(IdDict{Bonito.Observable,Any}(), Base.IdSet{Bonito.Observable}(), Any[])

function slot!(graph::RecordedGraph, obs::Bonito.Observable{T}) where {T}
    haskey(graph.slots, obs) && return graph.slots[obs]
    obs in graph.visiting && throw(ArgumentError("cyclic observable maps"))
    inputs = getfield(obs, :inputs)
    isempty(inputs) &&
        throw(ArgumentError("a compiled output depends on an observable outside the recorded widgets"))
    producer = first(inputs).f
    producer isa Bonito.Observables.MapCallback && all(input -> input.f === producer, inputs) ||
        throw(ArgumentError("a compiled output must have one map producer"))
    push!(graph.visiting, obs)
    args = map(producer.args) do arg
        arg isa Bonito.Observable ? slot!(graph, arg) : Ref(arg)
    end
    result = Ref{T}(obs[])
    push!(graph.steps, RecordedStep(producer.f, args, result))
    graph.slots[obs] = result
    delete!(graph.visiting, obs)
    return result
end

function recorded_program(inputs, outputs)
    graph = RecordedGraph()
    slots = map(inputs) do obs
        obs[] isa Int32 || throw(ArgumentError("compiled widget inputs must have Int32 values"))
        slot = Ref(obs[]::Int32)
        graph.slots[obs] = slot
        return slot
    end
    sinks = map(output -> slot!(graph, output.source), outputs)
    # One mutable state object owns each slot exactly once. Access by index
    # preserves identity across exports, including when a compiler materializes
    # its immutable constants at each use.
    cells = Any[]
    positions = IdDict{Any,Int}()
    derived = Base.IdSet{Any}(step.output for step in graph.steps)
    function bind(ref)
        index = get!(positions, ref) do
            # The initial HTML already contains the plots. Recompute derived
            # buffers on input instead of embedding those buffers in Wasm too.
            push!(cells, ref in derived && ref[] isa Vector{Float32} ? Ref(Float32[]) : ref)
            return length(cells)
        end
        return Val(index)
    end
    input_slots = map(bind, slots)
    output_slots = map(bind, sinks)
    steps = map(step -> RecordedStep(step.f, map(bind, step.args), bind(step.output)), Tuple(graph.steps))
    updates = map(input_slots) do input
        affected = Set((slot_index(input),))
        update_steps = Int[]
        for (index, step) in enumerate(steps)
            any(arg -> slot_index(arg) in affected, step.args) || continue
            push!(update_steps, index)
            push!(affected, slot_index(step.output))
        end
        publish = [i for i in eachindex(output_slots) if slot_index(output_slots[i]) in affected]
        return (; steps = update_steps, publish)
    end
    return (; state = RecordedState(Tuple(cells)), inputs = input_slots, steps, outputs = output_slots, updates)
end

output_binding(source::Bonito.Observable) = (; source, target = source, attribute = "")
output_binding(binding::NamedTuple) = binding
output_target(target::Bonito.Observable) = target
output_target(resolve::Function) = resolve()

function capture_recorded_app(app::App, io::IO, asset_dir::String)
    captured = Ref{Any}(nothing)
    session = Session(Bonito.NoConnection(); asset_server = Bonito.NoServer(), compression_enabled = false)
    capture = function (session, dom, outputs)
        captured[] === nothing || throw(ArgumentError("compile the app's widgets together in one record_states call"))
        outputs === nothing && throw(ArgumentError("declare the compiled outputs with record_states(session, dom; outputs)"))
        widgets, _ = Bonito.extract_widgets(dom)
        inputs = Tuple(Bonito.to_watch.(widgets))
        isempty(inputs) && throw(ArgumentError("the page has no recordable widget inputs"))
        allunique(inputs) || throw(ArgumentError("the compiled widgets must have distinct input observables"))
        rendered = Bonito.jsrender(session, dom)
        bindings = map(output_binding, Tuple(outputs isa Function ? outputs() : outputs))
        isempty(bindings) && throw(ArgumentError("the page has no compiled outputs"))
        captured[] = recorded_program(inputs, bindings)
        targets = map(binding -> output_target(binding.target), bindings)
        data = Bonito.BinaryAsset(session, [inputs..., targets...])
        types = [binding.source isa Bonito.Observable{Int32} ? "int" : "buffer" for binding in bindings]
        attributes = [binding.attribute for binding in bindings]
        publish = collect(map(update -> update.publish .- 1, captured[].updates))
        Bonito.on_document_load(session, js"""
            const url = new URL("./" + encodeURIComponent($asset_dir) + "/recorded.mjs", document.baseURI);
            return Promise.all([import(url), $data])
                .then(([driver, bytes]) => driver.connect(
                    Bonito.decode_binary(bytes, $(session.compression_enabled)),
                    $types, $attributes, $publish));
            """)
        return rendered
    end
    Bonito.set_metadata!(session, :record_widget_graph, capture)
    try
        Bonito.export_static(io, app; session)
        failure = session.init_error[]
        failure === nothing || throw(failure)
        captured[] === nothing && throw(ArgumentError("the app must call record_states with compiled outputs"))
        return captured[]
    finally
        close(session)
    end
end

function model_reference(step, state, model_files)
    f = step.f
    module_ = parentmodule(typeof(f))
    name = nameof(f)
    isdefined(module_, name) && getfield(module_, name) === f ||
        throw(ArgumentError("trimmed graphs need named functions in a standalone model file"))
    if module_ === Base || module_ === Core
        return "getproperty($module_, $(repr(name)))"
    end
    args = map(index -> typeof(slot(state, index)[]), step.args)
    file = String(first(Base.functionloc(f, Tuple{args...})))
    isfile(file) || throw(ArgumentError("could not find the model file for $name"))
    push!(model_files, abspath(file))
    return "getproperty(MODEL, $(repr(name)))"
end

function graph_source(io, program, entries)
    model_files = Set{String}()
    functions = map(step -> model_reference(step, program.state, model_files), program.steps)
    length(model_files) <= 1 ||
        throw(ArgumentError("put the trimmed graph's named callbacks in one standalone model module"))
    println(io, "include(", repr(joinpath(pkgdir(Whisk), "src", "recorded_runtime.jl")), ")")
    if !isempty(model_files)
        println(io, "const MODEL = include(", repr(only(model_files)), ")")
        println(io, "MODEL isa Module || error(\"the graph model file must return its module\")")
    end

    tuple_source(items) = "tuple(" * join(items, ", ") * ")"
    cells = tuple_source(map(cell -> "$(typeof(cell))($(repr(cell[])))", program.state.slots))
    println(io, "const STATE = RecordedRuntime.RecordedState($cells)")
    index_source(index) = "Val($(slot_index(index)))"
    steps = map(functions, program.steps) do f, step
        args = tuple_source(map(index_source, step.args))
        return "RecordedRuntime.RecordedStep($f, $args, $(index_source(step.output)))"
    end
    println(io, "const STEPS = $(tuple_source(steps))")
    for entry in entries
        println(io, "Base.@ccallable ", entry.source)
    end
    return nothing
end

function Whisk.compile_recorded(::Whisk.Compiler{true}, program, source, output;
                          project = Base.active_project(), builddir = Whisk.builddir(project),
                          jobs = min(Sys.CPU_THREADS, 8), trim = :safe, optlevel = 3)
    trim in (:safe, :unsafe) || throw(ArgumentError("use trim = :safe or :unsafe for a recorded graph"))
    entries = graph_entries(program)
    names = getproperty.(entries, :name)
    source_key = bytes2hex(Whisk.sha256(something(source, output)))[1:16]
    folder = mkpath(joinpath(builddir, source_key, "recorded"))
    driver = write_changed(joinpath(folder, "graph.jl"), sprint(graph_source, program, entries))
    wasm = Whisk.build(driver, folder; project, jobs, trim, optlevel, exports = String.(names))
    cp(wasm, joinpath(output, "graph.wasm"))
    cp(Whisk.loader(), joinpath(output, "julia.mjs"))
    return nothing
end

function export_recorded_app(destination::String, app::App, source, backend; options...)
    html = endswith(lowercase(destination), ".html") ? abspath(destination) :
        joinpath(abspath(destination), "index.html")
    folder = mkpath(dirname(html))
    assets = first(splitext(basename(html))) * "-wasm"
    mktempdir(folder) do stage
        output = mkdir(joinpath(stage, assets))
        cp(joinpath(@__DIR__, "recorded_graph.mjs"), joinpath(output, "recorded.mjs"))
        program = open(joinpath(stage, "index.html"), "w") do io
            capture_recorded_app(app, io, assets)
        end
        Whisk.compile_recorded(backend, program, source, output; options...)
        mv(output, joinpath(folder, assets); force = true)
        mv(joinpath(stage, "index.html"), html; force = true)
    end
    return html
end

export_recorded_app(::String, ::Routes, source, backend; options...) =
    throw(ArgumentError("ahead-of-time graph export takes a single Bonito.App"))
