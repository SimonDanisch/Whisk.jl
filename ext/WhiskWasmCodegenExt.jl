module WhiskWasmCodegenExt

import Whisk
using Whisk: RecordedRuntime
import WasmCodegen

function Whisk.compile_recorded(config::WasmCodegen.Config, program, source, output; options...)
    isempty(options) || throw(ArgumentError("unexpected WasmCodegen export options: $(keys(options))"))
    entries = map(RecordedRuntime.define_graph_entries(program)) do (f, args, name)
        return WasmCodegen.Entry(f, args; name)
    end
    compiled = Base.invokelatest(WasmCodegen.compile, entries; config)
    write(joinpath(output, "graph.wasm"), compiled.bytes)
    cp(WasmCodegen.JS_HOST, joinpath(output, "julia.mjs"))
    return nothing
end

end
