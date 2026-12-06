const KINDS = { "makie-lab-source": "source", "makie-lab-check": "check" };

export function connectNotebook(request) {
    const lifetime = new AbortController();
    window.addEventListener("message", event => {
        if (event.source !== window.parent || event.origin !== location.origin) return;
        const { type, id, markdown } = event.data ?? {};
        const kind = KINDS[type];
        if (!kind || !Number.isSafeInteger(id) || typeof markdown !== "string") return;
        request.notify(JSON.stringify({ kind, id, markdown }));
    }, { signal: lifetime.signal });
    window.addEventListener("pagehide", () => lifetime.abort(), { once: true });
    window.parent.postMessage({ type: "makie-lab-ready" }, location.origin);
}
