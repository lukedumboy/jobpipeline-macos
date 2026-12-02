// Synthetic desktop-shaped DOM fixture. It verifies diagnostics only; it is
// not a captured BOSS page and must not be treated as selector evidence.
const assert = require("node:assert/strict");

class FixtureElement {
    constructor(tagName, { id = "", classNames = [], text = "", attributes = {}, children = [], rect = { x: 0, y: 0, width: 400, height: 240 }, scrollHeight = rect.height } = {}) {
        this.tagName = tagName.toUpperCase();
        this.id = id;
        this._text = text;
        this.innerText = text;
        this.textContent = text;
        this.hidden = false;
        this.parentElement = null;
        this.children = children;
        this.clientHeight = rect.height;
        this.scrollHeight = scrollHeight;
        this.clientWidth = rect.width;
        this.scrollWidth = rect.width;
        this._rect = rect;
        this.classList = classNames;
        this.attributes = [
            ...(id ? [{ name: "id", value: id }] : []),
            ...(classNames.length ? [{ name: "class", value: classNames.join(" ") }] : []),
            ...Object.entries(attributes).map(([name, value]) => ({ name, value })),
        ];
        for (const child of children) child.parentElement = this;
    }
    getAttribute(name) { return this.attributes.find((attribute) => attribute.name === name)?.value || null; }
    setAttribute(name, value) {
        const existing = this.attributes.find((attribute) => attribute.name === name);
        if (existing) existing.value = String(value);
        else this.attributes.push({ name, value: String(value) });
    }
    removeAttribute(name) { this.attributes = this.attributes.filter((attribute) => attribute.name !== name); }
    remove() {
        if (!this.parentElement) return;
        this.parentElement.children = this.parentElement.children.filter((child) => child !== this);
        this.parentElement = null;
    }
    cloneNode(deep) {
        const clone = new FixtureElement(this.tagName, {
            text: this.innerText,
            attributes: Object.fromEntries(this.attributes.filter((attribute) => attribute.name !== "id" && attribute.name !== "class").map((attribute) => [attribute.name, attribute.value])),
            id: this.id,
            classNames: [...this.classList],
            rect: this._rect,
            scrollHeight: this.scrollHeight,
            children: deep ? this.children.map((child) => child.cloneNode(true)) : [],
        });
        return clone;
    }
    querySelectorAll(selector) {
        const selectors = selector.split(",").map((item) => item.trim());
        return descendants(this).filter((element) => selectors.some((item) => item === "*" || item.toUpperCase() === element.tagName));
    }
    getBoundingClientRect() { return this._rect; }
    get outerHTML() {
        const attributes = this.attributes.map((attribute) => ` ${attribute.name}="${attribute.value}"`).join("");
        return `<${this.tagName.toLowerCase()}${attributes}>${this.children.map((child) => child.outerHTML).join("") || this.innerText}</${this.tagName.toLowerCase()}>`;
    }
}

function descendants(element) {
    return element.children.flatMap((child) => [child, ...descendants(child)]);
}

const title = new FixtureElement("h1", { id: "job-title", text: "桌面端测试岗位", attributes: { onclick: "should-not-export" } });
const salary = new FixtureElement("span", { id: "job-salary", text: "薪资面议", attributes: { "data-token": "must-not-export" } });
const descriptionLabel = new FixtureElement("h2", { id: "description-label", text: "职位描述" });
const description = new FixtureElement("div", { id: "description-body", text: "负责产品方案与客户沟通。联系 13800138000 或 test@example.com。", attributes: { href: "/web/geek/jobs?session=private#detail" } });
const recruiter = new FixtureElement("p", { id: "recruiter-label", text: "招聘者：测试 HR" });
const address = new FixtureElement("p", { id: "address-label", text: "工作地址：示例路 1 号" });
const script = new FixtureElement("script", { id: "unwanted-script", text: "window.shouldNotRun = true" });
const detail = new FixtureElement("div", { id: "detail-panel", classNames: ["job-detail-body", "job-detail"], text: "桌面端测试岗位 薪资面议 职位描述 负责产品方案与客户沟通。招聘者：测试 HR。工作地址：示例路 1 号。这里是足够长的测试正文，用于模拟岗位详情区域的可见内容和结构摘要。", attributes: { "data-token": "must-not-export", style: "display:block" }, children: [title, salary, descriptionLabel, description, recruiter, address, script], rect: { x: 500, y: 80, width: 540, height: 700 } });
const list = new FixtureElement("section", { id: "job-list", classNames: ["jobs"], text: "岗位列表 示例职位 薪资。这里是足够长的列表文本，用于模拟可滚动的职位列表区域，并包含多个职位、公司和薪资信息，以满足受限诊断对候选容器可见文本长度的最小要求。", rect: { x: 0, y: 80, width: 420, height: 500 }, scrollHeight: 1200 });
const main = new FixtureElement("main", { id: "main-region", text: `${list.innerText} ${detail.innerText}`, children: [list, detail], rect: { x: 0, y: 0, width: 1080, height: 800 } });
const body = new FixtureElement("body", { text: main.innerText, children: [main], rect: { x: 0, y: 0, width: 1080, height: 800 } });
const html = new FixtureElement("html", { children: [body] });
body.parentElement = html;
const all = [html, body, main, list, detail, title, salary, descriptionLabel, description];

function matching(selector) {
    if (selector === "main, article, [role='main']") return [main];
    if (selector === "main, article, [role='main'], section") return [main, list];
    if (selector === "h1, h2, h3, h4") return [title, descriptionLabel];
    if (selector === "span, p, div") return [salary, description];
    if (selector === "meta[name], meta[property], meta[itemprop]") return [];
    if (selector === 'script[type="application/ld+json"]' || selector === 'script[type="application/json"]') return [];
    if (selector === "div.rec-position" || selector === "div.brandComBaseInfo" || selector === "div.reqular-box") return [];
    if (selector === "div.job-detail-body") return [detail];
    const idMatch = selector.match(/#([A-Za-z0-9_-]+)/);
    if (idMatch) return all.filter((element) => element.id === idMatch[1]);
    return [];
}

global.Element = FixtureElement;
global.Node = { TEXT_NODE: 3 };
global.NodeFilter = { SHOW_TEXT: 4 };
global.CSS = { escape: (value) => String(value).replace(/[^A-Za-z0-9_-]/g, "\\$&") };
global.browser = { runtime: { onMessage: { addListener() {} } } };
global.location = new URL("https://www.zhipin.com/web/geek/jobs");
global.document = {
    body,
    documentElement: html,
    title: "BOSS 直聘 - 测试",
    links: [],
    images: [],
    querySelectorAll: matching,
    querySelector(selector) { return matching(selector)[0] || null; },
    createTreeWalker(root) {
        const textNodes = [root, ...descendants(root)].filter((element) => element.innerText).map((parentElement) => ({
            get nodeValue() { return parentElement.innerText; },
            set nodeValue(value) { parentElement.innerText = String(value); parentElement.textContent = String(value); },
            parentElement,
        }));
        let index = 0;
        return { nextNode() { return textNodes[index++] || null; } };
    },
};
global.window = { getComputedStyle() { return { display: "block", visibility: "visible", overflow: "auto", maxHeight: "none" }; } };

const inspection = require("../Resources/content.js");
const data = inspection.inspectionData();

assert.equal(data.desktopInspection.context.desktopJobsRoute, true);
assert.ok(data.desktopInspection.containers.detailPanels.length >= 1);
assert.ok(data.desktopInspection.containers.jobLists.length >= 1);
assert.equal(data.desktopInspection.fields.title.length, 2);
assert.ok(data.desktopInspection.fields.salary.length >= 1);
assert.ok(data.desktopInspection.fields.jobDescription.length >= 1);
const titleNode = data.desktopInspection.fields.title[0].node;
assert.equal(titleNode.selectorVerified, true);
assert.equal(titleNode.selectorUnique, true);
assert.equal(titleNode.attributes["data-token"], undefined);
assert.equal(data.page.url, "https://www.zhipin.com/web/geek/jobs");
const snapshot = inspection.jobHTMLSnapshot();
assert.equal(snapshot.ok, true);
assert.match(snapshot.data.html, /job-detail-body/);
assert.doesNotMatch(snapshot.data.html, /should-not-export|must-not-export|unwanted-script/);
assert.doesNotMatch(snapshot.data.html, /13800138000|test@example\.com|\?session=private|#detail/);

const emptyBody = new FixtureElement("body", { text: "" });
const emptyHTML = new FixtureElement("html", { children: [emptyBody] });
emptyBody.parentElement = emptyHTML;
global.document = {
    body: emptyBody,
    documentElement: emptyHTML,
    title: "空页面",
    links: [],
    images: [],
    querySelectorAll() { return []; },
    querySelector() { return null; },
    createTreeWalker() { return { nextNode() { return null; } }; },
};
global.location = new URL("https://www.zhipin.com/");
const emptyData = inspection.inspectionData();
assert.equal(emptyData.desktopInspection.context.desktopJobsRoute, false);
assert.deepEqual(emptyData.desktopInspection.containers.detailPanels, []);
assert.deepEqual(emptyData.desktopInspection.fields.salary, []);
const emptySnapshot = inspection.jobHTMLSnapshot();
assert.equal(emptySnapshot.ok, false);
assert.equal(emptySnapshot.error.code, "job_detail_anchor_not_found");
console.log("synthetic inspection samples passed");
