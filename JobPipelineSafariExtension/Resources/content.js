(() => {
    const MAX_JOB_TEXT_LENGTH = 12000;
    const MAX_BODY_TEXT_LENGTH = 60000;
    const MAX_SAMPLE_LENGTH = 700;
    const SENSITIVE_ATTRIBUTE = /token|cookie|password|secret|session|authorization|auth|credential|key/i;

    function compactText(value) { return String(value || "").replace(/\s+/g, " ").trim(); }
    function sample(value, limit = MAX_SAMPLE_LENGTH) { const text = compactText(value); return text.length > limit ? `${text.slice(0, limit)}…` : text; }
    function visibleText(element) {
        if (!element || element.hidden || element.getAttribute("aria-hidden") === "true") return "";
        const style = window.getComputedStyle(element);
        return style.display === "none" || style.visibility === "hidden" ? "" : compactText(element.innerText || element.textContent);
    }
    function textFromJSONLD(value) { return typeof value === "string" ? compactText(new DOMParser().parseFromString(value, "text/html").body.textContent) : compactText(value); }
    function firstJobPosting(value) {
        if (!value || typeof value !== "object") return null;
        if (Array.isArray(value)) return value.map(firstJobPosting).find(Boolean) || null;
        const types = Array.isArray(value["@type"]) ? value["@type"] : [value["@type"]];
        return types.includes("JobPosting") ? value : firstJobPosting(value["@graph"]);
    }
    function readJSONLD() { for (const script of document.querySelectorAll('script[type="application/ld+json"]')) { try { const job = firstJobPosting(JSON.parse(script.textContent)); if (job) return job; } catch (_) {} } return null; }
    function mainText() {
        const candidates = [...document.querySelectorAll("main, article, [role='main']")].map(visibleText).filter((text) => text.length >= 80);
        if (candidates.length) return candidates.sort((left, right) => right.length - left.length)[0];
        const clone = document.body.cloneNode(true);
        clone.querySelectorAll("script, style, noscript, nav, header, footer, aside, dialog, [role='dialog']").forEach((element) => element.remove());
        return compactText(clone.innerText || clone.textContent);
    }
    function metaContent(name) { return compactText(document.querySelector(`meta[property="${name}"], meta[name="${name}"]`)?.content); }
    const SCHEMA_VERSION = "1.0";
    const EXPANSION_CONTROL_TEXT = new Set(["查看全部", "收起", "展开"]);
    const EXTRACTABLE_FIELD_PATHS = [
        "job.title", "job.salary_text", "job.location_text", "job.experience_text", "job.education_text", "job.description", "job.page_tags",
        "company.name", "company.short_name", "company.size_text", "company.industry_text", "company.financing_text",
        "recruiter.name", "recruiter.title", "recruiter.company_text", "workplace.address_text",
    ];

    function isLoginPage(text) { return /登录后|请登录|扫码登录|账号登录|登录即可/.test(text); }
    function nullableText(value) { const text = String(value || "").replace(/\s+/g, " ").trim(); return text || null; }
    function elementText(element) { return nullableText(element?.innerText ?? element?.textContent); }
    function preservedText(element) {
        if (!element) return null;
        const rendered = String(element.innerText || "");
        const source = String(element.textContent || "");
        const isFolded = element.classList?.contains("four-lines") || Boolean(element.closest?.(".four-lines"));
        const raw = isFolded && source.length > rendered.length ? source : (rendered || source);
        const lines = raw.replace(/\r\n?/g, "\n").split("\n").map((line) => line.replace(/\u00a0/g, " ").trim());
        const withoutControls = lines.filter((line) => !EXPANSION_CONTROL_TEXT.has(line));
        while (withoutControls[0] === "") withoutControls.shift();
        while (withoutControls[withoutControls.length - 1] === "") withoutControls.pop();
        const text = withoutControls.join("\n").replace(/\s*(?:查看全部|收起|展开)\s*$/, "");
        return text || null;
    }
    function firstText(root, selectors) {
        for (const selector of selectors) {
            const value = elementText(root?.querySelector(selector));
            if (value) return value;
        }
        return null;
    }
    function allElements(root, selector) { try { return [...(root?.querySelectorAll(selector) || [])]; } catch (_) { return []; } }
    function salaryText(jobContent) {
        const candidates = allElements(jobContent, ":scope > div, div");
        return candidates.map(elementText).find((text) => /(?:\d+(?:\.\d+)?(?:-\d+(?:\.\d+)?)?\s*[KkWw](?:[·/][^\s]+)?|面议)/.test(text || "")) || null;
    }
    function requirementTexts(jobHeader) {
        const values = allElements(jobHeader, "span")
            .filter((element) => !element.classList?.contains("job-brandComInfo"))
            .flatMap((element) => (elementText(element) || "").split("·").map((value) => value.trim()).filter(Boolean));
        let location = null, experience = null, education = null;
        for (const value of values) {
            if (!experience && /(?:经验不限|应届|\d+(?:-\d+|\+)?年|\d+年以上)/.test(value)) experience = value;
            else if (!education && /(?:学历不限|高中|中专|大专|本科|硕士|博士)/.test(value)) education = value;
            else if (!location) location = value;
        }
        return { location, experience, education };
    }
    function shortCompanyName(brandInfo) {
        if (!brandInfo) return null;
        const textNodes = [...(brandInfo.childNodes || [])]
            .filter((node) => node.nodeType === Node.TEXT_NODE)
            .map((node) => nullableText(node.nodeValue))
            .filter(Boolean);
        const childCandidate = [...(brandInfo.children || [])]
            .map(elementText)
            .find((value) => value && !/(?:[A-Z][+]?轮|天使轮|未融资|已上市|战略投资)/.test(value));
        const candidate = textNodes[0] || childCandidate || elementText(brandInfo);
        return candidate?.replace(/\s*(?:[A-Z][+]?轮|天使轮|未融资|已上市|战略投资).*$/, "").trim() || null;
    }
    function companyFacts(companyBox) {
        const factText = firstText(companyBox, [":scope > p", "p"]);
        const result = { financing: null, size: null, industry: null };
        if (!factText) return result;
        const remaining = [];
        for (const part of factText.split(/[·•]/).map((value) => value.trim()).filter(Boolean)) {
            if (!result.financing && /(?:[A-Z][+]?轮|天使轮|未融资|已上市|战略投资)/.test(part)) result.financing = part;
            else if (!result.size && /(?:\d+\s*(?:-|至|~)\s*\d+\s*人|\d+\+?人|少于\d+人)/.test(part)) result.size = part;
            else remaining.push(part);
        }
        result.industry = remaining.join(" · ") || null;
        return result;
    }
    function safeSourceURL() { const url = new URL(location.href); ["sid", "_security_check", "date8", "openWeapp", "fromSource"].forEach((key) => url.searchParams.delete(key)); return `${url.origin}${url.pathname}${url.search}`; }
    function domDiagnostics() {
        return { readyState: document.readyState, title: compactText(document.title), url: safeSourceURL(), nodes: { currentJob: Boolean(document.querySelector("div.rec-position")), company: Boolean(document.querySelector("div.rec-position div.brandComBaseInfo")), recruiter: Boolean(document.querySelector("div.boss-message")), recommendations: Boolean(document.querySelector("div.reqular-box")) } };
    }
    function pageState() { return JobPipelinePageState.classify({ url: location.href, title: document.title, text: document.body?.innerText, hasJobContainer: Boolean(document.querySelector("div.rec-position")) }); }
    function jobContainerReady() { return pageState().state === "job_ready"; }
    function waitForJobContainer(timeoutMs = 20_000) {
        const initialState = pageState();
        if (initialState.state === "job_ready") return Promise.resolve(domDiagnostics());
        if (initialState.state === "security_verification_required") return Promise.reject(Object.assign(new Error("BOSS 页面要求安全验证。"), { code: initialState.state, evidence: initialState.evidence }));
        return new Promise((resolve, reject) => {
            const observer = new MutationObserver(() => {
                const state = pageState();
                if (state.state === "job_ready") { cleanup(); resolve(domDiagnostics()); }
                if (state.state === "security_verification_required") { cleanup(); reject(Object.assign(new Error("BOSS 页面要求安全验证。"), { code: state.state, evidence: state.evidence })); }
            });
            const timer = setTimeout(() => { cleanup(); reject(new Error("等待 div.rec-position 超时")); }, timeoutMs);
            function cleanup() { clearTimeout(timer); observer.disconnect(); }
            observer.observe(document.documentElement, { childList: true, characterData: true, subtree: true });
        });
    }
    function emptyResult(status = "error", errors = []) {
        return {
            job: { title: null, salary_text: null, location_text: null, experience_text: null, education_text: null, description: null, page_tags: null },
            company: { name: null, short_name: null, size_text: null, industry_text: null, financing_text: null },
            recruiter: { name: null, title: null, company_text: null },
            workplace: { address_text: null },
            metadata: { source_url: safeSourceURL(), extracted_at: new Date().toISOString(), status, schema_version: SCHEMA_VERSION, missing_fields: [...EXTRACTABLE_FIELD_PATHS], errors },
        };
    }
    function finalizeResult(result) {
        result.metadata.missing_fields = EXTRACTABLE_FIELD_PATHS.filter((path) => path.split(".").reduce((value, key) => value?.[key], result) == null);
        const hasValidJobContent = Boolean(result.job.title || result.job.salary_text || result.job.description || result.company.name || result.company.short_name);
        const hasCoreFields = Boolean(
            result.job.title && result.job.salary_text && result.job.location_text &&
            result.job.experience_text && result.job.education_text &&
            result.job.description && result.company.name
        );
        result.metadata.status = hasCoreFields ? "success" : hasValidJobContent ? "partial" : "error";
        if (!hasValidJobContent) result.metadata.errors.push("no_verified_job_fields");
        return result;
    }
    function jobData() {
        const pageText = compactText(document.body?.innerText);
        if (isLoginPage(pageText)) return emptyResult("blocked", ["login_required"]);
        const state = pageState();
        if (state.state === "security_verification_required") return emptyResult("blocked", ["security_verification_required"]);
        const current = document.querySelector("div.rec-position");
        if (!current) return emptyResult("error", ["job_container_not_found"]);
        const jobContent = current.querySelector(".job-cotent") || current.querySelector(".job-content");
        const jobHeader = jobContent?.querySelector("h2") || null;
        const requirements = requirementTexts(jobHeader);
        const companyBox = current.querySelector(".brandComBaseInfo");
        const facts = companyFacts(companyBox);
        const recruiterBox = document.querySelector("div.boss-message");
        const recruiterRoleAndCompany = elementText(recruiterBox?.querySelector(".info-labels > span"));
        const result = emptyResult("error");
        result.job.title = firstText(current, [".job-cotent h2 > p", ".job-content h2 > p"]);
        result.job.salary_text = salaryText(jobContent);
        result.job.location_text = requirements.location;
        result.job.experience_text = requirements.experience;
        result.job.education_text = requirements.education;
        result.job.description = preservedText(current.querySelector(".rec-detail > .detail-text") || current.querySelector(".rec-detail .detail-text"));
        result.company.name = firstText(companyBox, [":scope > span", "span"]);
        result.company.short_name = shortCompanyName(current.querySelector(".job-brandComInfo"));
        result.company.size_text = facts.size;
        result.company.industry_text = facts.industry;
        result.company.financing_text = facts.financing;
        result.recruiter.name = firstText(recruiterBox, ["h2.name > p"]);
        result.recruiter.title = recruiterRoleAndCompany?.split("·")[0]?.trim() || null;
        result.recruiter.company_text = recruiterRoleAndCompany?.split("·").slice(1).join("·").trim() || null;
        result.workplace.address_text = preservedText(current.querySelector("p.detail-text.address"));
        return finalizeResult(result);
    }
    function safeURL(value) { try { const url = new URL(value, location.href); return url.origin === location.origin ? `${url.pathname}${url.hash}` : url.origin; } catch (_) { return ""; } }
    function reportURL() { return `${location.origin}${location.pathname}`; }
    function selectorFor(element) {
        if (!(element instanceof Element)) return "";
        const parts = []; let current = element;
        while (current && current !== document.body && parts.length < 5) {
            let part = current.tagName.toLowerCase();
            if (current.id) { part += `#${CSS.escape(current.id)}`; parts.unshift(part); break; }
            const classes = [...current.classList].filter((name) => /^[A-Za-z][A-Za-z0-9_-]{0,60}$/.test(name)).slice(0, 2);
            if (classes.length) part += classes.map((name) => `.${CSS.escape(name)}`).join("");
            const siblings = [...(current.parentElement?.children || [])].filter((item) => item.tagName === current.tagName);
            if (siblings.length > 1) part += `:nth-of-type(${siblings.indexOf(current) + 1})`;
            parts.unshift(part); current = current.parentElement;
        }
        return `body > ${parts.join(" > ")}`;
    }
    function safeAttributes(element) {
        const attributes = {};
        for (const attribute of element.attributes || []) {
            const name = attribute.name.toLowerCase(); if (SENSITIVE_ATTRIBUTE.test(name)) continue;
            if (name === "id" || name === "class" || name === "role" || name === "title" || name === "itemprop" || name === "itemscope" || name === "itemtype" || name.startsWith("aria-") || name.startsWith("data-")) attributes[name] = sample(attribute.value, 180);
            else if (name === "href" || name === "src") { const safe = safeURL(attribute.value); if (safe) attributes[name] = safe; }
        }
        return attributes;
    }
    function nodeSummary(element, label) {
        const text = visibleText(element);
        return { label, tag: element.tagName.toLowerCase(), selector: selectorFor(element), textSample: sample(text), textLength: text.length, attributes: safeAttributes(element), parent: element.parentElement ? { tag: element.parentElement.tagName.toLowerCase(), selector: selectorFor(element.parentElement), textSample: sample(visibleText(element.parentElement), 260) } : null, childTags: [...element.children].slice(0, 12).map((child) => child.tagName.toLowerCase()) };
    }
    function semanticRegions() {
        const hints = [["岗位名称与薪资", /薪资|职位|岗位/], ["工作地点、经验和学历", /经验|学历|地点|地址|城市/], ["岗位描述正文", /职位描述|岗位职责|工作内容|职位详情/], ["任职要求", /任职要求|职位要求|任职资格/], ["招聘者", /招聘者|招聘顾问|HR|人事/], ["公司信息", /公司|融资|规模|行业/], ["详细地址", /详细地址|工作地址|上班地址/], ["其他职位", /其他职位|相似职位|推荐职位/]];
        const results = [], seen = new Set(), walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT); let node;
        while ((node = walker.nextNode())) {
            const text = compactText(node.nodeValue); if (!text || text.length > 180) continue;
            for (const [label, pattern] of hints) {
                if (!pattern.test(text)) continue; let container = node.parentElement;
                while (container && container !== document.body) { const length = visibleText(container).length; if (length >= text.length && length <= 12000 && /^(section|article|main|div|li)$/i.test(container.tagName)) break; container = container.parentElement; }
                if (!container) continue; const key = `${label}:${selectorFor(container)}`;
                if (!seen.has(key)) { seen.add(key); results.push(nodeSummary(container, label)); }
            }
        }
        return results.slice(0, 32);
    }
    function measuredContainer(element, field) {
        const visible = visibleText(element), raw = compactText(element.textContent), style = window.getComputedStyle(element);
        const children = [...element.children].slice(0, 40).map((child) => {
            const childText = visibleText(child);
            return { tag: child.tagName.toLowerCase(), selector: selectorFor(child), textLength: childText.length, textSample: sample(childText, 320), attributes: safeAttributes(child) };
        });
        const parentText = visibleText(element.parentElement);
        return { field, found: true, ...nodeSummary(element, field), descendantNodeCount: element.querySelectorAll("*").length, rawTextLength: raw.length,
            parentTextLength: parentText.length, parentAdditionalTextSample: sample(parentText.replace(visible, ""), 360),
            visibility: { display: style.display, visibility: style.visibility, overflow: style.overflow, maxHeight: style.maxHeight, clientHeight: element.clientHeight, scrollHeight: element.scrollHeight, visuallyClipped: element.scrollHeight > element.clientHeight || style.overflow === "hidden" },
            directChildren: children };
    }
    function anchoredContainers() {
        // These selectors are evidence from the user's actual report, not inferred keyword matches.
        const anchors = [
            ["Current job region (candidate)", "div.rec-position"],
            ["Company full-name / attributes region", "div.brandComBaseInfo"],
            ["Other positions region (excluded from current job)", "div.reqular-box"],
        ];
        return anchors.map(([field, selector]) => {
            const elements = [...document.querySelectorAll(selector)];
            return { field, selector, count: elements.length, nodes: elements.map((element) => measuredContainer(element, field)) };
        });
    }
    function metaSummary() { return [...document.querySelectorAll("meta[name], meta[property], meta[itemprop]")].filter((meta) => !SENSITIVE_ATTRIBUTE.test(`${meta.name} ${meta.getAttribute("property")} ${meta.getAttribute("itemprop")}`)).slice(0, 80).map((meta) => ({ key: meta.getAttribute("name") || meta.getAttribute("property") || meta.getAttribute("itemprop"), content: sample(meta.content, 500) })); }
    function valueShape(value) { if (Array.isArray(value)) return { kind: "array", length: value.length, itemKinds: [...new Set(value.slice(0, 5).map((item) => typeof item))] }; if (value && typeof value === "object") return { kind: "object", keys: Object.keys(value).slice(0, 40) }; return { kind: typeof value, sample: sample(value, 180) }; }
    function structuredDataSummary() { const inspect = (type) => [...document.querySelectorAll(`script[type="${type}"]`)].map((script, index) => { try { return { index, format: type, ...valueShape(JSON.parse(script.textContent)) }; } catch (_) { return { index, format: type, parseError: true }; } }); return { jsonLD: inspect("application/ld+json"), embeddedJSON: inspect("application/json") }; }
    function inspectionData() {
        const bodyText = compactText(document.body?.innerText), raw = bodyText.slice(0, MAX_BODY_TEXT_LENGTH);
        return { reportVersion: 2, generatedAt: new Date().toISOString(), page: { url: reportURL(), hasQueryParameters: Boolean(location.search), title: compactText(document.title), readyState: document.readyState }, bodyText: raw, bodyTextLength: bodyText.length, bodyTextTruncated: bodyText.length > raw.length, pageStructure: { mainLikeElements: [...document.querySelectorAll("main, article, [role='main']")].map((element) => nodeSummary(element, "main-like container")), anchoredContainers: anchoredContainers(), linkCount: document.links.length, imageCount: document.images.length }, meta: metaSummary(), structuredData: structuredDataSummary(), notes: ["容器锚点来自本轮已确认的真实页面报告；不会把 reqular-box 的推荐岗位当作当前岗位。", "此报告基于生成时页面已渲染的公开 DOM；不会请求 BOSS 私有接口。", "选择器是现场 DOM 摘要，不保证跨页面或网站版本稳定。", "URL 查询参数、Cookie、Token、密码及疑似凭据属性不会导出。"] };
    }
    browser.runtime.onMessage.addListener((request, _sender, sendResponse) => {
        try {
            if (request?.type === "jobPipeline.readJob") sendResponse({ ok: true, data: jobData() });
            else if (request?.type === "jobPipeline.waitForJob") {
                waitForJobContainer(request.timeoutMs).then((diagnostics) => sendResponse({ ok: true, data: diagnostics })).catch((error) => sendResponse({ ok: false, code: error.code || "job_not_ready", error: error.message || String(error), diagnostics: { ...domDiagnostics(), evidence: error.evidence || null }, stack: error.stack || null }));
                return true;
            } else if (request?.type === "jobPipeline.diagnostics") sendResponse({ ok: true, data: domDiagnostics() });
            else if (request?.type === "jobPipeline.inspectPage") sendResponse({ ok: true, data: inspectionData() });
            else sendResponse({ ok: false, error: "不支持的扩展消息。" });
        } catch (error) { sendResponse({ ok: false, error: `页面读取失败：${error.message || String(error)}`, diagnostics: domDiagnostics(), stack: error.stack || null }); }
        return false;
    });
    if (typeof module !== "undefined" && module.exports) {
        module.exports = { jobData, preservedText, companyFacts, requirementTexts, shortCompanyName, finalizeResult };
    }
})();
