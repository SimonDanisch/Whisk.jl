import { instantiate } from "./julia.mjs";

export async function connect(bindings, types, attributes, updates) {
    const response = await fetch(new URL("graph.wasm", import.meta.url));
    if (!response.ok) throw new Error(`Graph download failed (HTTP ${response.status})`);
    const { instance } = await instantiate(await response.arrayBuffer());
    const exports = instance.exports;
    exports.init_recorded_graph();
    const publish = types.map((type, index) => {
        const sink = bindings[updates.length + index];
        const name = `output${index + 1}`;
        const read = exports[name];
        if (type === "int") return () => sink.notify(read(), true);
        const size = exports[`${name}_length`];
        const attribute = attributes[index];
        return () => {
            const values = new Float32Array(size());
            for (let i = 0; i < values.length; i++) values[i] = read(i + 1);
            sink.notify(attribute ? [[attribute, values]] : values, true);
        };
    });
    for (let index = 0; index < updates.length; index++) {
        const update = exports[`input${index + 1}`];
        bindings[index].on(value => {
            update(value);
            for (const output of updates[index]) publish[output]();
        });
    }
}
