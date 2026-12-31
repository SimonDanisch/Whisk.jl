# Lorenz attractor explorer

Adjust the Lorenz system's coupling and driving force to integrate a new
16,384-step trajectory. The orbit, phase portrait, time series, and peak
height all update from that trajectory. The view angle rotates the orbit
without running the solver again.

Run this from a Julia project that contains Bonito, Whisk, WGLMakie,
WasmCodegen, and WasmTarget.

```julia
using Bonito, Whisk
import WasmCodegen, WasmTarget

source = abspath("dev/Whisk/examples/wasm-benchmark/recorded-graph/app.jl")
app = include(source)

backends = (
    "whisk" => Whisk.Compiler(),
    "trimmed" => Whisk.Compiler(trimmed = true),
    "wasmcodegen" => WasmCodegen.Config(),
    "wasmtarget" => Whisk.WasmTargetCompiler(),
)
for (folder, backend) in backends
    export_static(joinpath("site", folder, "index.html"), app;
                  connection = Whisk.WASMSession(source; backend))
end
```

Serve `site` over HTTP with `.wasm` files served as `application/wasm`.
The app and its widgets are shared. Full Whisk runs the application's Julia
session in the browser. The other builds compile the same acyclic graph of
typed `map` callbacks and use Bonito and WGLMakie's existing browser code to
show its output.

The app declares its outputs with `Bonito.record_states(session, dom; outputs)`.
The peak height updates a text readout, while the other three outputs send
Float32 coordinates to the existing WGLMakie position buffers. Use observables
for direct updates and `(source, target, attribute)` named tuples for buffer
updates. Give `target` as a function when the destination becomes available
during rendering.

The compiled graph supports `Int32` widget inputs and `Int32` or
`Vector{Float32}` outputs. Each compiler extracts the same graph from the app.
For trimmed Whisk, put the named numerical callbacks in a standalone model
module, as in `model.jl`. That lets the compiler build the graph without loading
the UI packages into the trimmed image.

Run the same browser check on each export. On Linux without a display, run
Electron under Xvfb.

```sh
for backend in whisk trimmed wasmcodegen wasmtarget; do
    electron --ozone-platform=x11 dev/Whisk/examples/wasm-benchmark/recorded-graph/check.cjs "site/$backend" || exit
done
```
