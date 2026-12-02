// Synthetic fixtures mirror the selectors verified in the BOSS DOM report.
// They are not captured production pages.
const assert = require("node:assert/strict");

global.Node = { TEXT_NODE: 3 };
let contentMessageListener = null;
global.browser = { runtime: { onMessage: { addListener(listener) { contentMessageListener = listener; } } } };
require("../Resources/page-state.js");
const desktopParser = require("../Resources/desktop-job-parser.js");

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

installDocument({ bodyText: "测试初始化页面" });
const extraction = require("../Resources/content.js");

{
    let response = null;
    const returnedAsync = contentMessageListener({ type: "jobPipeline.debugPing", requestId: "test_ping" }, null, (payload) => { response = payload; });
    assert.equal(returnedAsync, false);
    assert.equal(response.ok, true);
    assert.deepEqual(response.data, { alive: true, readyState: undefined });
    assert.equal(response.contentDiagnostics.listenerRegistered, true);
}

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

// Synthetic desktop fixture based on confirmed selectors. It is intentionally
// not a captured BOSS page and contains no user account data.
class DesktopElement {
    constructor({ text = "", query = {}, queryAll = {}, attributes = {} } = {}) {
        this.innerText = text;
        this.textContent = text;
        this.query = query;
        this.queryAll = queryAll;
        this.attributes = attributes;
    }
    querySelector(selector) { return this.query[selector] || null; }
    querySelectorAll(selector) { return this.queryAll[selector] || []; }
    getAttribute(name) { return this.attributes[name] || null; }
}

function desktopDocument({ detailPresent = true, activePresent = true, title = "续签专员", activeTitle = title, descriptionPresent = true, activeID = "job-123", detailID = activeID, companyName = "易点云", companyTitle = null, recruiterCompany = companyName, recruiterCompanyTitle = null } = {}) {
    const activeLink = new DesktopElement({ text: activeTitle, attributes: activeID ? { href: `/job_detail/${activeID}.html?sid=private` } : {} });
    const detailLink = new DesktopElement({ attributes: detailID ? { href: `/job_detail/${detailID}.html?securityId=private` } : {} });
    const active = new DesktopElement({ query: {
        "a.job-name": activeLink,
        "a.job-name[href]": activeLink,
        ".boss-name": new DesktopElement({ text: companyName, attributes: companyTitle ? { title: companyTitle } : {} }),
        "a.boss-info[href]": new DesktopElement({ text: companyName, attributes: { href: "/gongsi/123" } }),
    } });
    const recruiter = new DesktopElement({ query: {
        ".name": new DesktopElement({ text: "陈女士" }),
        ".boss-info-attr": new DesktopElement({ text: `${recruiterCompany} · HR`, attributes: recruiterCompanyTitle ? { title: `${recruiterCompanyTitle} · HR` } : {} }),
    } });
    const detail = new DesktopElement({
        query: {
            ".job-detail-header .job-name": new DesktopElement({ text: title }),
            ".job-detail-header .job-salary": new DesktopElement({ text: "\uE038-\uE032\uE033K" }),
            ".job-detail-body p.desc": descriptionPresent ? new DesktopElement({ text: "正文含隐藏样式候选" }) : null,
            ".job-boss-info": recruiter,
            ".job-address-desc": new DesktopElement({ text: "武汉洪山区康达智汇中心" }),
        },
        queryAll: {
            ".job-detail-header .tag-list li": [new DesktopElement({ text: "武汉" }), new DesktopElement({ text: "1年以内" }), new DesktopElement({ text: "本科" })],
            ".job-detail-body .job-label-list li": [new DesktopElement({ text: "五险一金" }), new DesktopElement({ text: "周末双休" })],
            'a[href*="/job_detail/"]': detailID ? [detailLink] : [],
        },
    });
    return {
        querySelector(selector) {
            if (selector === "div.job-detail-box") return detailPresent ? detail : null;
            if (selector === "div.job-card-wrap.active") return activePresent ? active : null;
            return null;
        },
    };
}

function companyPositionsDocument({ activePresent = true, activeID = "company-job-123", detailID = activeID, companyName = "示例公司科技有限公司", bannerCompany = companyName, bannerPresent = true } = {}) {
    const activeLink = new DesktopElement({ text: "公司页当前岗位", attributes: { href: `/job_detail/${activeID}.html?sid=private` } });
    const active = new DesktopElement({ query: {
        "a.job-name[href]": activeLink,
        ".boss-name": new DesktopElement({ text: "王女士" }),
    } });
    const recruiter = new DesktopElement({ query: {
        ".name": new DesktopElement({ text: "李女士" }),
        ".boss-info-attr": new DesktopElement({ text: `${companyName} · 招聘主管` }),
    } });
    const detail = new DesktopElement({
        query: {
            ".more-job-btn[href]": new DesktopElement({ attributes: { href: `/job_detail/${detailID}.html?securityId=private` } }),
            ".job-detail-header .job-name": new DesktopElement({ text: "公司页当前岗位" }),
            ".job-detail-header .job-salary": new DesktopElement({ text: "12-18K" }),
            ".job-detail-body p.desc": new DesktopElement({ text: "RAW HTML 中不应直接作为 JD 使用" }),
            ".job-boss-info": recruiter,
            ".job-address-desc": new DesktopElement({ text: "北京市朝阳区示例路 1 号" }),
        },
        queryAll: {
            ".job-detail-header .tag-list li": [new DesktopElement({ text: "北京" }), new DesktopElement({ text: "3-5年" }), new DesktopElement({ text: "本科" })],
            ".job-detail-body .job-label-list li": [new DesktopElement({ text: "五险一金" })],
        },
    });
    const inactiveCard = new DesktopElement();
    return {
        querySelector(selector) {
            if (selector === ".company-position-box .position-job-list li.job-card-box") return activePresent ? active : inactiveCard;
            if (selector === ".company-position-box .position-job-list li.job-card-box.active") return activePresent ? active : null;
            if (selector === ".position-job-content .job-detail-box") return detail;
            if (selector === ".company-banner .info-primary .info .name h1") return bannerPresent ? new DesktopElement({ text: bannerCompany }) : null;
            return null;
        },
    };
}

function standaloneDesktopDocument({ title = "海外技术支持工程师", salary = "10-20K", descriptionPresent = true, companyName = "示例云科技", companyTitle = null, companyPresent = true, businessName = null } = {}) {
    const recruiter = new DesktopElement({ query: {
        ".name, h1, h2, h3": new DesktopElement({ text: "李女士 刚刚活跃" }),
        ".job-boss-title, .job-boss-info-title, .info-append, .title": new DesktopElement({ text: "招聘主管" }),
    } });
    const company = new DesktopElement({
        query: { ".name, h2, h3, a": new DesktopElement({ text: companyName, attributes: companyTitle ? { title: companyTitle } : {} }) },
        queryAll: {
            ".company-info li, .company-stat li, .company-tag, .company-label": [
                new DesktopElement({ text: "B轮" }),
                new DesktopElement({ text: "100-499人" }),
                new DesktopElement({ text: "企业服务" }),
            ],
        },
    });
    const primary = new DesktopElement({ query: {
        ".name h1": new DesktopElement({ text: title }),
        ".salary": new DesktopElement({ text: salary }),
        ".text-city": new DesktopElement({ text: "上海" }),
        ".text-experiece": new DesktopElement({ text: "3-5年" }),
        ".text-degree": new DesktopElement({ text: "本科" }),
    } });
    const description = descriptionPresent ? new DesktopElement({ text: "岗位职责第一段\n岗位职责第二段" }) : null;
    return {
        querySelector(selector) {
            if (selector === "div.job-detail-box") return null;
            if (selector === ".job-primary") return primary;
            if (selector === ".job-detail > .job-detail-section > .job-sec-text") return description;
            if (selector === ".job-detail > .job-detail-section > .job-boss-info") return recruiter;
            if (selector === ".job-location .location-address") return new DesktopElement({ text: "上海市浦东新区示例路 8 号" });
            if (selector === ".sider-company .company-info") return companyPresent ? company : null;
            if (selector === ".job-detail-company .business-info-box li.company-name") return businessName === null ? null : {
                childNodes: [{ nodeType: 1, textContent: "公司名称" }, { nodeType: 3, nodeValue: businessName }],
            };
            if (selector === 'link[rel="canonical"]') return new DesktopElement({ attributes: { href: "/job_detail/standalone-123.html?securityId=private" } });
            return null;
        },
        querySelectorAll(selector) {
            if (selector === ".job-detail > .job-detail-section") return [];
            return [];
        },
    };
}

global.DOMParser = class {
    parseFromString(rawHTML) {
        if (rawHTML === "missing-detail") return desktopDocument({ detailPresent: false });
        if (rawHTML === "missing-active") return desktopDocument({ activePresent: false });
        if (rawHTML === "mismatch") return desktopDocument({ activeTitle: "另一岗位", detailID: "job-999" });
        if (rawHTML === "same-id-title-diff") return desktopDocument({ title: "售后技术工程师管培（海外/国内）（出差保加利亚等）", activeTitle: "售后技术工程师管培（海外/国内）", activeID: "1e42dbfff42818320nN939q4F1FQ" });
        if (rawHTML === "different-id-same-title") return desktopDocument({ detailID: "job-999" });
        if (rawHTML === "no-active-id") return desktopDocument({ activeID: null, detailID: "job-123" });
        if (rawHTML === "no-ids") return desktopDocument({ activeID: null, detailID: null });
        if (rawHTML === "company-positions") return companyPositionsDocument();
        if (rawHTML === "company-positions-id-mismatch") return companyPositionsDocument({ detailID: "company-job-999" });
        if (rawHTML === "company-positions-no-active") return companyPositionsDocument({ activePresent: false });
        if (rawHTML === "company-positions-company-mismatch") return companyPositionsDocument({ bannerCompany: "另一家公司" });
        if (rawHTML === "company-positions-banner-suffix") return companyPositionsDocument({ bannerCompany: "示例公司科技有限公司招聘" });
        if (rawHTML === "company-positions-no-banner") return companyPositionsDocument({ bannerPresent: false });
        if (rawHTML === "truncated-company-with-title") return desktopDocument({
            companyName: "北京远航...",
            companyTitle: "北京远航科技有限公司",
            recruiterCompany: "北京远航...",
            recruiterCompanyTitle: "北京远航科技有限公司",
        });
        if (rawHTML === "truncated-company-without-title") return desktopDocument({
            companyName: "北京远航...",
            recruiterCompany: "北京远航...",
        });
        if (rawHTML === "standalone") return standaloneDesktopDocument();
        if (rawHTML === "business-complete") return standaloneDesktopDocument({ businessName: " 示例企业（上海）有限公司 ", companyName: "示例..." });
        if (rawHTML === "business-no-card") return standaloneDesktopDocument({ businessName: "示例企业有限公司", companyPresent: false });
        if (rawHTML === "business-priority") return standaloneDesktopDocument({ businessName: "示例企业有限公司", companyName: "示例企业" });
        if (rawHTML === "business-empty") return standaloneDesktopDocument({ businessName: "  " });
        if (rawHTML === "business-truncated") return standaloneDesktopDocument({ businessName: "示例..." });
        if (rawHTML === "business-both-truncated") return standaloneDesktopDocument({ businessName: "示例…", companyName: "示例..." });
        if (rawHTML === "standalone-truncated-company-with-title") return standaloneDesktopDocument({
            companyName: "上海云服...",
            companyTitle: "上海云服务科技有限公司",
        });
        if (rawHTML === "standalone-truncated-company-without-title") return standaloneDesktopDocument({ companyName: "上海云服..." });
        if (rawHTML === "standalone-missing-description") return standaloneDesktopDocument({ descriptionPresent: false });
        if (rawHTML === "standalone-unknown-salary") return standaloneDesktopDocument({ salary: "\uE039-\uE050K" });
        return desktopDocument();
    }
};

{
    const result = extraction.parseDesktopJob("synthetic-desktop-html", { baseURL: "https://www.zhipin.com/web/geek/jobs" });
    assert.equal(result.metadata.status, "partial");
    assert.equal(result.job.title, "续签专员");
    assert.equal(result.job.salary_text, "7-12K");
    assert.equal(result.job.location_text, "武汉");
    assert.equal(result.job.experience_text, "1年以内");
    assert.equal(result.job.education_text, "本科");
    assert.deepEqual(result.job.page_tags, ["五险一金", "周末双休"]);
    assert.equal(result.job.description, null);
    assert.ok(result.metadata.errors.includes("desktop_description_visibility_unverified"));
    assert.equal(result.company.name, "易点云");
    assert.equal(result.recruiter.name, "陈女士");
    assert.equal(result.recruiter.title, "HR");
    assert.equal(result.recruiter.company_text, "易点云");
    assert.equal(result.workplace.address_text, "武汉洪山区康达智汇中心");
    assert.equal(result.metadata.source_url, "https://www.zhipin.com/job_detail/job-123.html");
}
assert.deepEqual(extraction.parseDesktopJob("missing-detail").metadata.errors, ["desktop_job_detail_not_found"]);
assert.deepEqual(extraction.parseDesktopJob("missing-active").metadata.errors, ["desktop_active_job_not_found"]);
assert.deepEqual(extraction.parseDesktopJob("mismatch").metadata.errors, ["desktop_job_identity_mismatch"]);
assert.equal(extraction.parseDesktopJob("same-id-title-diff").job.title, "售后技术工程师管培（海外/国内）（出差保加利亚等）");
assert.deepEqual(extraction.parseDesktopJob("different-id-same-title").metadata.errors, ["desktop_job_identity_mismatch"]);
assert.equal(extraction.parseDesktopJob("no-active-id").metadata.status, "partial");
assert.equal(extraction.parseDesktopJob("no-ids").metadata.status, "partial");
{
    const result = extraction.parseDesktopJob("company-positions", {
        baseURL: "https://www.zhipin.com/gongsi/job/example.html",
        visibleDescription: "实时可见 JD 第一段\n实时可见 JD 第二段",
    });
    assert.equal(result.metadata.status, "success");
    assert.equal(result.job.title, "公司页当前岗位");
    assert.equal(result.job.description, "实时可见 JD 第一段\n实时可见 JD 第二段");
    assert.equal(result.company.name, "示例公司科技有限公司");
    assert.equal(result.recruiter.company_text, "示例公司科技有限公司");
    assert.equal(result.metadata.source_url, "https://www.zhipin.com/job_detail/company-job-123.html");
}
assert.deepEqual(extraction.parseDesktopJob("company-positions-id-mismatch", {
    baseURL: "https://www.zhipin.com/gongsi/job/example.html",
}).metadata.errors, ["desktop_job_identity_mismatch"]);
assert.deepEqual(extraction.parseDesktopJob("company-positions-no-active", {
    baseURL: "https://www.zhipin.com/gongsi/job/example.html",
}).metadata.errors, ["desktop_company_active_job_not_found"]);
assert.deepEqual(extraction.parseDesktopJob("company-positions-company-mismatch", {
    baseURL: "https://www.zhipin.com/gongsi/job/example.html",
}).metadata.errors, ["desktop_company_identity_mismatch"]);
{
    const result = extraction.parseDesktopJob("company-positions-banner-suffix", {
        baseURL: "https://www.zhipin.com/gongsi/job/example.html",
        visibleDescription: "实时可见 JD",
    });
    assert.equal(result.metadata.status, "success");
    assert.equal(result.company.name, "示例公司科技有限公司");
}
{
    const result = extraction.parseDesktopJob("company-positions-no-banner", {
        baseURL: "https://www.zhipin.com/gongsi/job/example.html",
        visibleDescription: "实时可见 JD",
    });
    assert.equal(result.metadata.status, "success");
    assert.equal(result.company.name, "示例公司科技有限公司");
    assert.ok(result.metadata.errors.includes("desktop_company_banner_not_found"));
}
{
    const result = extraction.parseDesktopJob("truncated-company-with-title", { baseURL: "https://www.zhipin.com/web/geek/jobs" });
    assert.equal(result.company.name, "北京远航科技有限公司");
    assert.equal(result.recruiter.company_text, "北京远航科技有限公司");
    assert.ok(!result.metadata.errors.includes("desktop_company_name_truncated"));
    assert.ok(!result.metadata.errors.includes("desktop_recruiter_company_truncated"));
}
{
    const result = extraction.parseDesktopJob("truncated-company-without-title", { baseURL: "https://www.zhipin.com/web/geek/jobs" });
    assert.equal(result.company.name, null);
    assert.equal(result.recruiter.company_text, null);
    assert.equal(result.recruiter.title, "HR");
    assert.ok(result.metadata.errors.includes("desktop_company_name_truncated"));
    assert.ok(result.metadata.errors.includes("desktop_recruiter_company_truncated"));
}

{
    const result = desktopParser.parseDesktopJob("standalone", {
        baseURL: "https://www.zhipin.com/job_detail/standalone-123.html?securityId=private",
        visibleDescription: "岗位职责第一段\n岗位职责第二段",
    });
    assert.equal(result.metadata.status, "success");
    assert.equal(result.metadata.source_url, "https://www.zhipin.com/job_detail/standalone-123.html");
    assert.equal(result.job.title, "海外技术支持工程师");
    assert.equal(result.job.salary_text, "10-20K");
    assert.equal(result.job.location_text, "上海");
    assert.equal(result.job.experience_text, "3-5年");
    assert.equal(result.job.education_text, "本科");
    assert.equal(result.job.description, "岗位职责第一段\n岗位职责第二段");
    assert.equal(result.company.name, "示例云科技");
    assert.equal(result.company.size_text, "100-499人");
    assert.equal(result.company.industry_text, "企业服务");
    assert.equal(result.company.financing_text, "B轮");
    assert.equal(result.recruiter.name, "李女士");
    assert.equal(result.recruiter.title, "招聘主管");
    assert.equal(result.workplace.address_text, "上海市浦东新区示例路 8 号");
}
{
    const result = desktopParser.parseDesktopJob("standalone-missing-description", { baseURL: "https://www.zhipin.com/job_detail/standalone-123.html" });
    assert.equal(result.metadata.status, "partial");
    assert.ok(result.metadata.missing_fields.includes("job.description"));
}
assert.deepEqual(desktopParser.parseDesktopJob("standalone-unknown-salary", {
    visibleDescription: "岗位职责第一段\n岗位职责第二段",
}).metadata.errors, ["desktop_salary_decode_failed"]);
{
    const result = desktopParser.parseDesktopJob("standalone-truncated-company-with-title", {
        visibleDescription: "岗位职责第一段\n岗位职责第二段",
    });
    assert.equal(result.company.name, "上海云服务科技有限公司");
    assert.ok(!result.metadata.errors.includes("desktop_company_name_truncated"));
}
{
    const result = desktopParser.parseDesktopJob("standalone-truncated-company-without-title", {
        visibleDescription: "岗位职责第一段\n岗位职责第二段",
    });
    assert.equal(result.company.name, null);
    assert.ok(result.metadata.errors.includes("desktop_company_name_truncated"));
}
for (const [fixture, expected] of [
    ["business-complete", "示例企业（上海）有限公司"],
    ["business-no-card", "示例企业有限公司"],
    ["business-priority", "示例企业有限公司"],
    ["business-empty", "示例云科技"],
    ["business-truncated", "示例云科技"],
    ["standalone", "示例云科技"],
]) {
    const result = desktopParser.parseDesktopJob(fixture, { visibleDescription: "岗位职责" });
    assert.equal(result.company.name, expected, fixture);
    assert.equal(result.metadata.company_name_source || null, fixture.startsWith("business-") && !["business-empty", "business-truncated"].includes(fixture) ? "business_registration" : null, fixture);
    assert.ok(!result.metadata.errors.includes("desktop_company_name_truncated"), fixture);
}
{
    const result = desktopParser.parseDesktopJob("business-both-truncated", { visibleDescription: "岗位职责" });
    assert.equal(result.company.name, null);
    assert.ok(result.metadata.errors.includes("desktop_company_name_truncated"));
}

assert.equal(desktopParser.decodeDesktopSalary("\uE038-\uE032\uE033K").value, "7-12K");
assert.equal(desktopParser.decodeDesktopSalary("\uE03A-\uE032\uE035K").value, "9-14K");
assert.equal(desktopParser.decodeDesktopSalary("\uE035\uE031-\uE037\uE031K·\uE032\uE035薪").value, "40-60K·14薪");
assert.equal(desktopParser.decodeDesktopSalary("\uE039-\uE032\uE034K").value, "8-13K");
assert.equal(desktopParser.decodeDesktopSalary("10-20K").value, "10-20K");
assert.deepEqual(desktopParser.decodeDesktopSalary("\uE039-\uE050K"), { value: null, error: "desktop_salary_decode_failed" });

console.log("synthetic extraction samples passed");
