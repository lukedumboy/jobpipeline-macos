const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

class ElementFixture {
    constructor() {
        this.dataset = {};
        this.textContent = "";
        this.value = "";
        this.hidden = false;
        this.disabled = false;
        this.childElementCount = 0;
        this.style = {};
        this.classList = { toggle() {} };
    }
    addEventListener() {}
    replaceChildren() { this.childElementCount = 0; }
    append() { this.childElementCount += 1; }
    remove() {}
    focus() {}
    select() {}
    click() {}
}

const requiredIDs = [
    "status-badge", "status-message", "refresh", "problem", "problem-title", "problem-detail",
    "capture-content", "job-title", "job-salary", "company-name", "requirement-chips", "details-section",
    "details-list", "description-section", "job-description", "description-toggle", "copy", "copy-json",
    "copy-diagnostics",
];
const elements = new Map(requiredIDs.map((id) => [`#${id}`, new ElementFixture()]));
const documentFixture = {
    querySelector(selector) { return elements.get(selector) || null; },
    createElement() { return new ElementFixture(); },
    body: new ElementFixture(),
    execCommand() { return false; },
};

const sourcePath = path.join(__dirname, "../Resources/popup.js");
const source = fs.readFileSync(sourcePath, "utf8").replace(/^import ".*";\n/gm, "");
const context = vm.createContext({
    document: documentFixture,
    browser: {},
    navigator: { clipboard: { writeText: async () => {} } },
    location: { hostname: "safari-web-extension", pathname: "/popup.html" },
    URL,
    Blob,
    TextEncoder,
    setTimeout,
    console,
    JobPipelinePopupMessaging: { requestPageData: async () => { throw new Error("expected fixture message failure"); } },
    JobPipelineDesktopParser: { parseDesktopJob() { throw new Error("desktop parser should not run in initialization fixture"); } },
});
vm.runInContext(source, context, { filename: sourcePath });

(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
    assert.equal(elements.get("#refresh").disabled, false);
    assert.equal(elements.get("#copy-json").disabled, true);
    assert.equal(elements.get("#copy-diagnostics").disabled, false);
    console.log("popup initialization with hidden experiment controls passed");
})().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
