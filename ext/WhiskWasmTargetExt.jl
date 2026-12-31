module WhiskWasmTargetExt

import Whisk
using Whisk: RecordedRuntime
import WasmTarget

function Whisk.compile_recorded(config::Whisk.WasmTargetCompiler, program, source, output; options...)
    isempty(options) || throw(ArgumentError("unexpected WasmTarget export options: $(keys(options))"))
    entries = RecordedRuntime.define_graph_entries(program)
    bytes = Base.invokelatest(WasmTarget.compile_multi, entries; optimize = config.optimize)
    write(joinpath(output, "graph.wasm"), bytes)
    write(joinpath(output, "julia.mjs"), "export const instantiate = bytes => WebAssembly.instantiate(bytes);\n")
    return nothing
end

end
