module RecordedRuntime

struct RecordedStep{F,A,S}
    f::F
    args::A
    output::S
end

mutable struct RecordedState{S}
    slots::S
end

slot_index(::Val{I}) where {I} = I
slot(state::RecordedState, ::Val{I}) where {I} = state.slots[I]

run_recorded_steps!(state, ::Tuple{}) = nothing
function run_recorded_steps!(state, steps::Tuple)
    step = first(steps)
    args = map(index -> slot(state, index)[], step.args)
    slot(state, step.output)[] = step.f(args...)
    return run_recorded_steps!(state, Base.tail(steps))
end

function update_recorded!(state, steps, input, value::Int32)
    slot(state, input)[] = value
    run_recorded_steps!(state, steps)
    return value
end

# These signatures are the browser ABI of the graph compilers. Numbered entries
# keep tuple access static even when the graph has differently typed outputs.
function graph_entries(program)
    entries = NamedTuple{(:name, :args, :source),Tuple{Symbol,Tuple,String}}[]
    push!(entries, (; name = :init_recorded_graph, args = (),
                    source = "init_recorded_graph()::Int32 = (RecordedRuntime.run_recorded_steps!(STATE, STEPS); Int32(0))"))
    for (i, input) in enumerate(program.inputs)
        input_index = slot_index(input)
        steps = join(("STEPS[$index]" for index in program.updates[i].steps), ", ")
        push!(entries, (; name = Symbol("input", i), args = (Int32,),
                        source = "input$i(value::Int32)::Int32 = RecordedRuntime.update_recorded!(STATE, tuple($steps), Val($input_index), value)"))
    end
    for (i, output) in enumerate(program.outputs)
        stored = "STATE.slots[$(slot_index(output))][]"
        value = slot(program.state, output)
        if value isa Ref{Int32}
            push!(entries, (; name = Symbol("output", i), args = (),
                            source = "output$i()::Int32 = $stored"))
        elseif value isa Ref{Vector{Float32}}
            push!(entries, (; name = Symbol("output", i, "_length"), args = (),
                            source = "output$(i)_length()::Int32 = length($stored)"))
            push!(entries, (; name = Symbol("output", i), args = (Int32,),
                            source = "output$i(index::Int32)::Float32 = $(stored)[index]"))
        else
            throw(ArgumentError("compiled outputs must be Observable{Int32} or Observable{Vector{Float32}}"))
        end
    end
    return entries
end

function define_graph_entries(program)
    scope = Module(gensym(:RecordedExports))
    Core.eval(scope, :(const RecordedRuntime = $(@__MODULE__)))
    Core.eval(scope, :(const STATE = $(program.state)))
    Core.eval(scope, :(const STEPS = $(program.steps)))
    return map(graph_entries(program)) do entry
        (Core.eval(scope, Meta.parse(entry.source)), entry.args, String(entry.name))
    end
end

end
