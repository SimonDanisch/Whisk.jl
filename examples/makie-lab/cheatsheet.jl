# Makie Lab's model reads cheatsheet.md, written for it, followed by reference.md, which
# this file generates from Makie: every plot function with the first sentence of its
# docstring, and the attribute names of the common blocks and plots.
#
#     include("examples/makie-lab/cheatsheet.jl")
#     MakieLabCheatsheet.write_reference()   # regenerate reference.md
#     MakieLabCheatsheet.check_examples()    # run every example of cheatsheet.md
module MakieLabCheatsheet

include("check.jl")

const HERE = @__DIR__

function first_sentence(name)
    text = string(Base.Docs.doc(Base.Docs.Binding(Makie, Symbol(name))))
    paragraphs = filter(p -> !isempty(strip(p)) && !startswith(strip(p), "```") && !startswith(strip(p), "#"),
                        split(text, r"\n\s*\n"))
    isempty(paragraphs) && return ""
    return first(split(replace(strip(first(paragraphs)), '\n' => ' '), r"(?<=\.)\s"))
end

# The plot functions Makie documents. `timeseries` plots a live signal and is left out.
function plot_functions(; skip=("timeseries",))
    folder = joinpath(pkgdir(Makie), "src", "documentation", "plots")
    names = [first(splitext(file)) for file in readdir(folder) if endswith(file, ".md")]
    return sort!(filter(name -> !(name in skip), names))
end

function reference(; common=(:Axis => Makie.Axis, :Axis3 => Makie.Axis3, :lines => Makie.Lines,
        :scatter => Makie.Scatter, :barplot => Makie.BarPlot, :hist => Makie.Hist, :heatmap => Makie.Heatmap,
        :text => Makie.Text, :errorbars => Makie.Errorbars, :surface => Makie.Surface,
        :Legend => Makie.Legend, :Colorbar => Makie.Colorbar, :Slider => Makie.Slider))
    index = join(("- `$(name)!(ax, ...)`: " * first_sentence(name) for name in plot_functions()), '\n')
    attributes = join(("- `$name`: " * join(sort(attribute_list(type)), ", ") for (name, type) in common), '\n')
    return "## All plot functions\n\nEach also exists without `!` (new figure) and with a grid position.\n\n" *
        index * "\n\n## Attribute names\n\n" * attributes * "\n"
end

write_reference(path=joinpath(HERE, "reference.md")) = write(path, reference())

"""The system prompt of Makie Lab's model."""
system_prompt(folder=HERE) =
    rstrip(read(joinpath(folder, "cheatsheet.md"), String)) * "\n\n" * read(joinpath(folder, "reference.md"), String)

"""Run every example of the cheatsheet with the page's check; return the failures."""
function check_examples(path=joinpath(HERE, "cheatsheet.md"))
    failures = []
    for code in notebook_cells(read(path, String))
        result = check_answer("```julia\n" * code * "\n```\n")
        result.ok || push!(failures, (; code, result.summary))
    end
    return failures
end

end
