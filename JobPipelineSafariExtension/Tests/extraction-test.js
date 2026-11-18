// Synthetic fixtures mirror the selectors verified in the BOSS DOM report.
// They are not captured production pages.
const assert = require("node:assert/strict");

global.Node = { TEXT_NODE: 3 };
global.browser = { runtime: { onMessage: { addListener() {} } } };
require("../Resources/page-state.js");

class ElementFixture {
    constructor({ innerText = "", textContent = innerText, classNames = [], children = [], query = {}, queryAll = {} } = {}) {
        this.innerText = innerText;
        this.textContent = textContent;
        this.children = children;
        this.childNodes = [];
        this.query = query;
        this.queryAll = queryAll;
        this.classList = { contains: (name) => classNames.includes(name) };
    }
    querySelector(selector) { return this.query[selector] || null; }
    querySelectorAll(selector) { return this.queryAll[selector] || []; }
    contains() { return false; }
}

function textNode(value) { return { nodeType: Node.TEXT_NODE, nodeValue: value }; }
function installDocument({ bodyText = "", current = null, recruiter = null, title = "BOSS直聘", url = "https://www.zhipin.com/job/example?sid=private" } = {}) {
    global.location = new URL(url);
    global.document = {
        title,
        body: { innerText: bodyText },
        querySelector(selector) {
            if (selector === "div.rec-position") return current;
            if (selector === "div.boss-message") return recruiter;
            return null;
        },
    };
}

const extraction = require("../Resources/content.js");

function jobFixture({ facts = "B轮 · 100-499人 · 人工智能", recruiter = true, folded = false, requirementsText = "上海·3-5年·本科" } = {}) {
    const description = new ElementFixture({
        innerText: "职责第一段\n\n职责第二段\n查看全部",
        textContent: folded ? "职责第一段\n\n职责第二段\n\n职责第三段\n查看全部" : "职责第一段\n\n职责第二段\n查看全部",
        classNames: folded ? ["four-lines"] : [],
    });
    const address = new ElementFixture({ innerText: "上海市浦东新区示例路 1 号" });
    const brand = new ElementFixture({ innerText: "示例科技 B轮", classNames: ["job-brandComInfo"] });
    brand.childNodes = [textNode("示例科技 "), textNode("B轮")];
    const header = new ElementFixture({ queryAll: { span: [brand, new ElementFixture({ innerText: requirementsText })] } });
    const jobContent = new ElementFixture({
        query: { h2: header },
        queryAll: { ":scope > div, div": [new ElementFixture({ innerText: "25-40K·14薪" })] },
    });
    const company = new ElementFixture({
        query: { ":scope > span": new ElementFixture({ innerText: "上海示例科技有限公司" }), span: new ElementFixture({ innerText: "上海示例科技有限公司" }), ":scope > p": new ElementFixture({ innerText: facts }), p: new ElementFixture({ innerText: facts }) },
    });
    const current = new ElementFixture({
        query: {
            ".job-cotent": jobContent,
            ".rec-detail > .detail-text": description,
            ".rec-detail .detail-text": description,
            ".brandComBaseInfo": company,
            ".job-brandComInfo": brand,
            "p.detail-text.address": address,
            ".job-cotent h2 > p": new ElementFixture({ innerText: "资深产品经理" }),
        },
    });
    const recruiterBox = recruiter ? new ElementFixture({
        query: { "h2.name > p": new ElementFixture({ innerText: "曹女士" }), ".info-labels > span": new ElementFixture({ innerText: "高级人力资源经理 · 示例科技" }) },
    }) : null;
    return { current, recruiterBox };
}

{
    // Real DOM shape: adjacent company and combined requirement spans under h2.
    const { current, recruiterBox } = jobFixture({ requirementsText: "武汉·1-3年·本科" });
    installDocument({ bodyText: "职位详情", current, recruiter: recruiterBox });
    const result = extraction.jobData();
    assert.equal(result.company.short_name, "示例科技");
    assert.equal(result.job.location_text, "武汉");
    assert.equal(result.job.experience_text, "1-3年");
    assert.equal(result.job.education_text, "本科");
    assert.equal(result.metadata.status, "success");
}

{
    const { current, recruiterBox } = jobFixture();
    installDocument({ bodyText: "职位详情", current, recruiter: recruiterBox });
    const result = extraction.jobData();
    assert.equal(result.metadata.status, "success");
    assert.equal(result.job.title, "资深产品经理");
    assert.equal(result.job.salary_text, "25-40K·14薪");
    assert.equal(result.job.location_text, "上海");
    assert.equal(result.job.experience_text, "3-5年");
    assert.equal(result.job.education_text, "本科");
    assert.equal(result.job.description, "职责第一段\n\n职责第二段");
    assert.equal(result.company.short_name, "示例科技");
    assert.equal(result.company.financing_text, "B轮");
    assert.equal(result.company.size_text, "100-499人");
    assert.equal(result.company.industry_text, "人工智能");
    assert.equal(result.recruiter.name, "曹女士");
    assert.equal(result.workplace.address_text, "上海市浦东新区示例路 1 号");
    assert.equal(result.job.page_tags, null);
    assert.equal(result.metadata.source_url.includes("sid="), false);
}

{
    const { current, recruiterBox } = jobFixture({ folded: true, facts: "100-499人 · 人工智能", recruiter: false });
    installDocument({ bodyText: "职位详情", current, recruiter: recruiterBox });
    const result = extraction.jobData();
    assert.equal(result.job.description, "职责第一段\n\n职责第二段\n\n职责第三段");
    assert.equal(result.company.financing_text, null);
    assert.equal(result.company.size_text, "100-499人");
    assert.equal(result.company.industry_text, "人工智能");
    assert.equal(result.recruiter.name, null);
    assert.ok(result.metadata.missing_fields.includes("recruiter.name"));
}

{
    const { current, recruiterBox } = jobFixture();
    delete current.query[".rec-detail > .detail-text"];
    delete current.query[".rec-detail .detail-text"];
    installDocument({ bodyText: "职位详情", current, recruiter: recruiterBox });
    const result = extraction.jobData();
    assert.equal(result.metadata.status, "partial");
    assert.ok(result.metadata.missing_fields.includes("job.description"));
}

{
    const { current, recruiterBox } = jobFixture({ requirementsText: "武汉" });
    installDocument({ bodyText: "职位详情", current, recruiter: recruiterBox });
    const result = extraction.jobData();
    assert.equal(result.metadata.status, "partial");
    assert.ok(result.metadata.missing_fields.includes("job.experience_text"));
    assert.ok(result.metadata.missing_fields.includes("job.education_text"));
}

installDocument({ bodyText: "请登录后查看职位", title: "登录 - BOSS直聘" });
assert.equal(extraction.jobData().metadata.status, "blocked");
assert.deepEqual(extraction.jobData().metadata.errors, ["login_required"]);

installDocument({ bodyText: "当前 IP 地址可能存在异常访问行为\n点击按钮进行验证", title: "安全验证 - BOSS直聘", url: "https://m.zhipin.com/web/passport/zp/verify.html?sid=private" });
assert.equal(extraction.jobData().metadata.status, "blocked");
assert.deepEqual(extraction.jobData().metadata.errors, ["security_verification_required"]);

installDocument({ bodyText: "空白页面", title: "BOSS直聘" });
assert.equal(extraction.jobData().metadata.status, "error");
assert.deepEqual(extraction.jobData().metadata.errors, ["job_container_not_found"]);

console.log("synthetic extraction samples passed");
