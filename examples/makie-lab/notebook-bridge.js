export function connectNotebook(source) {
    const lifetime = new AbortController();
    window.addEventListener("message", event => {
        if (event.source === window.parent && event.origin === location.origin &&
            event.data?.type === "makie-lab-source" && typeof event.data.code === "string") {
            source.notify(event.data.code);
        }
    }, { signal: lifetime.signal });
    window.addEventListener("pagehide", () => lifetime.abort(), { once: true });
    window.parent.postMessage({ type: "makie-lab-ready" }, location.origin);
}
