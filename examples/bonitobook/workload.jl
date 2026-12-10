using Bonito, BonitoBook, WGLMakie
using BonitoBook: Components

# BonitoBook's own widgets, which the notebooks use, are operated as a reader does it
# (`Bonito.operate`): what their page side sets is what Bonito's widgets of the same kind
# set. The page of a slider also works out the value that belongs to its place, and
# reports it.
function Bonito.operate(frontend::Bonito.WorkloadFrontend, slider::Components.Slider; places::Int = 5)
    for index in Bonito.spread(collect(eachindex(slider.values[])), places)
        for (observable, payload) in (slider.index => index, slider.value => slider.values[][index])
            if isnothing(Bonito.registered_key(frontend, observable))
                observable[] = payload
            else
                frontend[observable] = payload
            end
        end
        sleep(0.1)
    end
    return nothing
end
Bonito.page_states(dropdown::Components.Dropdown) = dropdown.option_index => collect(eachindex(dropdown.options[]))
Bonito.page_states(checkbox::Components.Checkbox) = checkbox.value => [!checkbox.value[], checkbox.value[]]
Bonito.page_states(button::Components.Button) = button.value => [true]

operated(x) = Bonito.is_operated(x) || x isa Union{Components.Slider,Components.Dropdown,Components.Checkbox,Components.Button}

function exercise_book!(session)
    book = Bonito.get_metadata(session, :book)
    # The default workload has already initialized the displayed figures.
    # Exercise the cell widgets while the sessions that render them are open.
    frontend = Bonito.get_metadata(session, :precompile_frontend)
    cells = book.runner.mod
    if frontend !== nothing
        for name in names(cells; all = true)
            isdefined(cells, name) || continue
            value = Base.invokelatest(getglobal, cells, name)
            operated(value) && Bonito.operate(frontend, value)
        end
    end
    BonitoBook.run_all!(book)
    for text in ("prin", "Base.ma", "xs.", "using LinearAl", "lines(xs; col", "sin(1")
        BonitoBook.get_completions(text, lastindex(text), cells)
    end
    sleep(3.0) # allow animations and figure updates to run
    return nothing
end

function warmup_notebook!(session)
    exercise_book!(session)
    extra = demo_app(joinpath(@__DIR__, "workload.md"))
    Bonito.serve_workload(extra, Bonito.WebWorker(), nothing; precompile_workload = exercise_book!)
    return nothing
end
