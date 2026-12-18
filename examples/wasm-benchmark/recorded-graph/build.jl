module RecordedGraphDemo

using Bonito, Whisk
import WasmCodegen, WasmTarget, WGLMakie

function build_demo(output; backend = WasmCodegen.Config(), options...)
    source = joinpath(@__DIR__, "app.jl")
    app = include(source)
    connection = Whisk.WASMSession(source; backend, options...)
    Base.invokelatest(Bonito.export_static, joinpath(output, "index.html"), app; connection)
    return output
end

if abspath(PROGRAM_FILE) == @__FILE__
    name, output = ARGS
    backend = get(Dict(
        "whisk" => Whisk.Compiler(),
        "trimmed" => Whisk.Compiler(trimmed = true),
        "wasmcodegen" => WasmCodegen.Config(),
        "wasmtarget" => Whisk.WasmTargetCompiler(),
    ), name) do
        error("unknown demo backend: $name")
    end
    build_demo(output; backend)
end

end
