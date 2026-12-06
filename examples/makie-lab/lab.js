export class MakieLab {
    constructor(examples, elements) {
        this.examples = examples;
        this.elements = elements;
        this.chips = [...elements.chips.children];
        this.selected = 0;
        this.documentId = 0;
        this.generation = 0;
        this.pending = null;
        this.frame = null;
        this.notebookReady = false;
        this.checks = new Map();
        this.checkId = 0;
        this.waitingChecks = [];

        const { card, form, question, generate, toggle, starter, retry } = elements;
        this.chips.forEach((chip, index) => chip.addEventListener("click", () => this.select(index)));
        form.addEventListener("submit", event => {
            event.preventDefault();
            this.submitQuestion();
        });
        question.addEventListener("keydown", event => {
            if (event.key === "Enter" && (event.ctrlKey || event.metaKey)) {
                event.preventDefault();
                this.submitQuestion();
            }
        });
        question.addEventListener("input", () => this.updateExampleSelection());
        generate.addEventListener("click", () => { this.generation++; });
        starter.addEventListener("click", () => {
            const example = this.examples[this.selected];
            this.openDocument(example.instruction + "\n\n```julia\n" + example.code + "\n```\n",
                "Starter ready. Run a Julia cell with Shift+Enter.");
        });
        retry.addEventListener("click", () => this.startNotebook());
        window.addEventListener("message", event => this.notebookMessage(event));
        card.addEventListener("makie-lab-weights", ({ detail }) => this.showWeights(detail));
        card.addEventListener("makie-lab-check", ({ detail }) => this.checkAnswer(detail));
        card.addEventListener("makie-lab-answer", ({ detail: { markdown, reason, check } }) => {
            const corrections = check?.corrections === 1 ? "after 1 correction" : `after ${check?.corrections} corrections`;
            const status = reason === "limit"
                ? "The answer reached the model’s token limit. This notebook contains the response so far."
                : reason === "interrupted"
                    ? "Generation stopped. This notebook contains the response so far."
                    : check?.ok
                        ? `Answer ready. Its code ran in Julia ${check.corrections ? corrections : "without errors"}. Run a cell with Shift+Enter.`
                        : check?.ok === false
                            ? `Answer ready, but its code still fails in Julia: ${check.summary}`
                            : "Answer ready. Run a Julia cell with Shift+Enter.";
            this.openDocument(markdown, status, this.generation);
        });

        navigator.storage?.persist?.().catch(() => {});
        this.startNotebook();
        if (!toggle.disabled) toggle.click();
    }

    select(index) {
        this.selected = index;
        const example = this.examples[index];
        const { question, reference } = this.elements;
        question.value = example.question;
        reference.href = example.source;
        reference.textContent = example.reference;
        this.updateExampleSelection();
    }

    updateExampleSelection() {
        const { question, reference } = this.elements;
        this.chips.forEach((chip, index) =>
            chip.setAttribute("aria-pressed", String(question.value === this.examples[index].question)));
        reference.hidden = question.value !== this.examples[this.selected].question;
    }

    submitQuestion() {
        const { generate } = this.elements;
        if (!generate.hidden && !generate.disabled) generate.click();
    }

    showWeights({ loaded, total, cached, saved }) {
        const { weights, weightStatus } = this.elements;
        if (!total) return;
        const gigabytes = bytes => (bytes / 1e9).toFixed(2);
        weights.max = total;
        weights.value = loaded;
        weights.hidden = weightStatus.hidden = false;
        const source = cached ? " · " + gigabytes(cached) + " GB from cache" : "";
        const cacheStatus = saved ? "" : " · Some weights could not be saved for reloads";
        weightStatus.textContent = gigabytes(loaded) + " / " + gigabytes(total) + " GB of model weights" +
            source + cacheStatus;
    }

    setNotebookStatus(text, busy, received = null, total = null) {
        const { status, spinner, progress } = this.elements;
        status.textContent = text;
        spinner.hidden = !busy;
        progress.hidden = !total;
        if (total) {
            progress.max = total;
            progress.value = received;
        }
    }

    notebookError(text) {
        clearTimeout(this.startupTimer);
        this.notebookReady = false;
        this.elements.starter.disabled = true;
        this.elements.retry.hidden = false;
        this.setNotebookStatus(text, false);
    }

    watchNotebook() {
        clearTimeout(this.startupTimer);
        this.startupTimer = setTimeout(() => {
            this.notebookError("The notebook stopped responding. Retry to reuse the downloaded files.");
        }, 180000);
    }

    startNotebook() {
        const { mount, starter, retry } = this.elements;
        clearTimeout(this.startupTimer);
        this.notebookReady = false;
        starter.disabled = true;
        retry.hidden = true;
        if (typeof WebAssembly.Suspending !== "function") {
            this.setNotebookStatus("This browser cannot run the Julia notebook. Open Makie Lab in Chromium.", false);
            return;
        }
        const frame = mount.ownerDocument.createElement("iframe");
        frame.title = "Editable BonitoBook notebook";
        frame.src = "./whisk/";
        this.frame = frame;
        this.setNotebookStatus("Loading Julia…", true);
        this.watchNotebook();
        mount.replaceChildren(frame);
    }

    // The notebook runs the code of an answer in a scratch module and replies with
    // { ok, summary, feedback }. Without a reply, the answer goes out unchecked.
    checkAnswer({ markdown, respond }, seconds = 120) {
        const id = ++this.checkId;
        const finish = result => {
            clearTimeout(timer);
            this.checks.delete(id);
            respond(result);
        };
        const timer = setTimeout(() => finish({ ok: null, summary: "", feedback: "" }), seconds * 1000);
        this.checks.set(id, finish);
        const send = () => {
            this.setNotebookStatus("Running the answer’s code in Julia…", true);
            this.frame.contentWindow.postMessage({ type: "makie-lab-check", id, markdown }, location.origin);
        };
        if (this.notebookReady) send();
        else this.waitingChecks.push(send);
    }

    openDocument(markdown, status, generation = null) {
        this.pending = { id: ++this.documentId, markdown, status, generation };
        if (this.notebookReady) this.sendDocument();
    }

    sendDocument() {
        const { id, markdown } = this.pending;
        this.setNotebookStatus("Opening the Markdown in BonitoBook…", true);
        this.watchNotebook();
        this.frame.contentWindow.postMessage({ type: "makie-lab-source", id, markdown }, location.origin);
    }

    notebookMessage(event) {
        if (event.source !== this.frame?.contentWindow || event.origin !== location.origin) return;
        const { type, text, busy, received, total, id, error, ok, summary, feedback } = event.data ?? {};
        if (type === "whisk-startup") {
            if (busy) {
                this.watchNotebook();
                this.setNotebookStatus(text, true, received, total);
            } else {
                this.notebookError(text);
            }
        } else if (type === "makie-lab-ready") {
            clearTimeout(this.startupTimer);
            this.notebookReady = true;
            this.elements.starter.disabled = false;
            this.elements.retry.hidden = true;
            if (this.pending) this.sendDocument();
            else this.setNotebookStatus("Notebook ready. Run a Julia cell with Shift+Enter.", false);
            this.waitingChecks.splice(0).forEach(send => send());
        } else if (type === "makie-lab-checked") {
            this.checks.get(id)?.({ ok, summary, feedback });
        } else if (type === "makie-lab-document" && this.pending?.id === id) {
            clearTimeout(this.startupTimer);
            const { status, generation } = this.pending;
            this.pending = null;
            this.setNotebookStatus(error ?? status, false);
            if (!error && generation === this.generation) this.elements.output.hidden = true;
        }
    }
}
