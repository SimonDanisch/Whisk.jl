export class MakieLab {
    constructor(examples, elements) {
        this.examples = examples;
        this.elements = elements;
        this.chips = [...elements.chips.children];
        this.selected = 0;
        this.frame = null;
        this.notebookReady = false;
        this.pendingSource = null;

        const { form, question, open, starter, close, output } = elements;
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
        open.addEventListener("click", () => this.openNotebook(this.examples[this.selected].code));
        open.disabled = false;
        starter.addEventListener("click", () => this.loadSource(this.examples[this.selected].code));
        close.addEventListener("click", () => this.closeNotebook());
        this.answerObserver = new MutationObserver(() => this.addCodeActions());
        this.answerObserver.observe(output, { childList: true });
    }

    select(index) {
        this.selected = index;
        const example = this.examples[index];
        const { question, reference, code } = this.elements;
        question.value = example.question;
        reference.href = example.source;
        reference.textContent = example.reference;
        code.textContent = example.code;
        this.updateExampleSelection();
    }

    updateExampleSelection() {
        const { question, reference } = this.elements;
        this.chips.forEach((chip, index) =>
            chip.setAttribute("aria-pressed", String(question.value === this.examples[index].question)));
        reference.hidden = question.value !== this.examples[this.selected].question;
    }

    submitQuestion() {
        const { generate, toggle } = this.elements;
        if (!generate.hidden && !generate.disabled) generate.click();
        else if (!toggle.disabled && toggle.dataset.running !== "true") toggle.click();
    }

    loadSource(code) {
        this.frame.contentWindow.postMessage({ type: "makie-lab-source", code }, location.origin);
        this.elements.status.textContent = "To run the cell, click inside it and press Shift+Enter.";
    }

    openNotebook(code) {
        this.pendingSource = code;
        if (this.notebookReady) {
            this.loadSource(code);
            return;
        }
        if (this.frame) return;
        const { status, mount, preview, open, starter, close } = this.elements;
        if (typeof WebAssembly.Suspending !== "function") {
            status.textContent = "This browser lacks the WebAssembly support Whisk needs. Try Chromium.";
            return;
        }
        const frame = mount.ownerDocument.createElement("iframe");
        frame.title = "Editable Julia notebook";
        frame.src = "./whisk/";
        this.frame = frame;
        this.notebookLifetime = new AbortController();
        window.addEventListener("message", event => {
            if (event.source !== frame.contentWindow || event.origin !== location.origin ||
                event.data?.type !== "makie-lab-ready") return;
            clearTimeout(this.startupTimer);
            this.notebookLifetime.abort();
            this.notebookReady = true;
            starter.hidden = false;
            if (this.pendingSource !== this.examples[0].code) this.loadSource(this.pendingSource);
            else status.textContent = "Edit the code, then press Shift+Enter to run the cell.";
        }, { signal: this.notebookLifetime.signal });
        this.startupTimer = setTimeout(() => {
            status.textContent = "The notebook did not start. Close it and try again.";
        }, 180000);
        mount.replaceChildren(frame);
        mount.hidden = false;
        preview.hidden = true;
        open.hidden = true;
        close.hidden = false;
        status.textContent = "Loading Julia and WGLMakie…";
    }

    closeNotebook() {
        const { mount, preview, close, starter, open, status } = this.elements;
        this.notebookLifetime.abort();
        clearTimeout(this.startupTimer);
        mount.replaceChildren();
        this.frame = this.pendingSource = null;
        this.notebookReady = false;
        mount.hidden = true;
        preview.hidden = false;
        close.hidden = starter.hidden = true;
        open.hidden = false;
        status.textContent = "Open the notebook to edit and run Julia code in your browser.";
    }

    addCodeActions() {
        const { output } = this.elements;
        const document = output.ownerDocument;
        for (const block of output.querySelectorAll("pre")) {
            if (block.nextElementSibling?.classList.contains("code-actions")) continue;
            const code = block.textContent;
            const actions = document.createElement("div");
            actions.className = "code-actions";
            const copy = document.createElement("button");
            copy.type = "button";
            copy.textContent = "Copy code";
            copy.addEventListener("click", async () => {
                try {
                    await navigator.clipboard.writeText(code);
                    copy.textContent = "Copied";
                } catch {
                    copy.textContent = "Select the code to copy";
                }
            });
            actions.append(copy);
            if (block.dataset.language === "julia") {
                const load = document.createElement("button");
                load.type = "button";
                load.textContent = "Load in notebook";
                load.addEventListener("click", () => this.openNotebook(code));
                actions.append(load);
            }
            block.after(actions);
        }
    }
}
