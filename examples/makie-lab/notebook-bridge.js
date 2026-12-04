export function connectNotebook(request) {
    const lifetime = new AbortController();
    window.addEventListener("message", event => {
        if (event.source !== window.parent || event.origin !== location.origin) return;
        const { type, id, markdown } = event.data ?? {};
        if (type !== "makie-lab-source" || !Number.isSafeInteger(id) || typeof markdown !== "string") return;
        request.notify(JSON.stringify({ id, markdown }));
    }, { signal: lifetime.signal });
    window.addEventListener("pagehide", () => lifetime.abort(), { once: true });
    window.parent.postMessage({ type: "makie-lab-ready" }, location.origin);
}
