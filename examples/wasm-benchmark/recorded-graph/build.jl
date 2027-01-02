module RecordedGraphDemo

using Bonito, Whisk
import WasmCodegen, WasmTarget, WGLMakie

function build_demo(output; backend = WasmCodegen.Config(), label = "WasmCodegen", options...)
    source = joinpath(@__DIR__, "app.jl")
    app = include(source)
    connection = Whisk.WASMSession(source; backend, options...)
    page = joinpath(output, "index.html")
    Base.invokelatest(Bonito.export_static, page, app; connection)
    sign_build(page, label)
    return output
end

"The size of `bytes` as it is said: 3.1 MB, 10 kB."
readable_size(bytes) = bytes < 1e6 ? "$(round(Int, bytes / 1e3)) kB" : "$(round(bytes / 1e6; digits = 1)) MB"

"""
    sign_build(page, label)

End the exported `page` with a line that says which build it is (`label`), how large
its WebAssembly is, and where the other demos are. The size is only known once the
page is exported.
"""
function sign_build(page, label)
    modules = filter(endswith(".wasm"), readdir(joinpath(dirname(page), "index-wasm"); join = true))
    size = readable_size(sum(filesize, modules))
    line = "<footer class=\"build\">$label · $size of WebAssembly · " *
           "<a href=\"https://simondanisch.github.io/Whisk.jl/\">All Whisk demos</a></footer>"
    html = read(page, String)
    occursin("</main>", html) || error("the exported page has no <main> to end with the build's line")
    write(page, replace(html, "</main>" => line * "</main>"; count = 1))
    return page
end

if abspath(PROGRAM_FILE) == @__FILE__
    name, output = ARGS
    label, backend = get(Dict(
        "whisk" => ("Whisk", Whisk.Compiler()),
        "trimmed" => ("Trimmed Whisk", Whisk.Compiler(trimmed = true)),
        "wasmcodegen" => ("WasmCodegen", WasmCodegen.Config()),
        "wasmtarget" => ("WasmTarget", Whisk.WasmTargetCompiler()),
    ), name) do
        error("unknown demo backend: $name")
    end
    build_demo(output; backend, label)
end

end
