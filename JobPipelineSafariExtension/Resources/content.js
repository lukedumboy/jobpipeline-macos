(() => {
    const MAX_JOB_TEXT_LENGTH = 12000;
    const MAX_BODY_TEXT_LENGTH = 60000;
    const MAX_SAMPLE_LENGTH = 700;
    const SENSITIVE_ATTRIBUTE = /token|cookie|password|secret|session|authorization|auth|credential|key/i;
    const CONTENT_DIAGNOSTIC_LIMIT = 40;
    const contentDiagnostics = { initializedAt: new Date().toISOString(), listenerRegistered: false, messageCount: 0, recentEvents: [] };

    function diagnosticRequestId(value) { return typeof value === "string" ? value.slice(0, 96) : null; }
    function contentTrace(event, details = {}) {
        const entry = { at: new Date().toISOString(), event, ...details };
        contentDiagnostics.recentEvents.push(entry);
        if (contentDiagnostics.recentEvents.length > CONTENT_DIAGNOSTIC_LIMIT) contentDiagnostics.recentEvents.splice(0, contentDiagnostics.recentEvents.length - CONTENT_DIAGNOSTIC_LIMIT);
        console.debug("[JobPipeline Content]", event, details);
    }
    function contentDiagnosticsSnapshot() {
        return {
            initializedAt: contentDiagnostics.initializedAt,
            listenerRegistered: contentDiagnostics.listenerRegistered,
            messageCount: contentDiagnostics.messageCount,
            recentEvents: contentDiagnostics.recentEvents.slice(-12),
        };
    }
    contentTrace("initialized", { readyState: typeof document === "undefined" ? null : document.readyState });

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
    function parseDesktopJob(rawHTML, options = {}) {
        if (!globalThis.JobPipelineDesktopParser?.parseDesktopJob) return emptyResult("error", ["desktop_parser_unavailable"]);
        return globalThis.JobPipelineDesktopParser.parseDesktopJob(rawHTML, { baseURL: location.href, ...options });
    }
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
    const INSPECTION_LIMITS = Object.freeze({
        maxTextNodes: 900,
        maxCandidatesPerField: 6,
        maxContainerCandidates: 12,
        maxSemanticRegions: 12,
        maxAncestorDepth: 10,
        maxChildSummaries: 24,
    });
    function safeURL(value) {
        try {
            const url = new URL(value, location.href);
            // Query and hash values can carry transient, identifying, or signed data.
            return url.origin === location.origin ? url.pathname : url.origin;
        } catch (_) { return ""; }
    }
    function reportURL() { return `${location.origin}${location.pathname}`; }
    function cssEscape(value) { return globalThis.CSS?.escape ? CSS.escape(String(value)) : String(value).replace(/[^A-Za-z0-9_-]/g, "\\\\$&"); }
    function selectorSegment(element) {
        let segment = element.tagName.toLowerCase();
        if (element.id) return `${segment}#${cssEscape(element.id)}`;
        const classes = [...element.classList]
            .filter((name) => /^[A-Za-z][A-Za-z0-9_-]{0,60}$/.test(name))
            .slice(0, 2);
        if (classes.length) segment += classes.map((name) => `.${cssEscape(name)}`).join("");
        const siblings = [...(element.parentElement?.children || [])].filter((item) => item.tagName === element.tagName);
        if (siblings.length > 1) segment += `:nth-of-type(${siblings.indexOf(element) + 1})`;
        return segment;
    }
    function selectorMatch(selector, element) {
        try {
            const matches = [...document.querySelectorAll(selector)];
            return { matchCount: matches.length, verified: matches.includes(element), unique: matches.length === 1 && matches[0] === element };
        } catch (_) { return { matchCount: 0, verified: false, unique: false }; }
    }
    function selectorInfo(element) {
        if (!(element instanceof Element)) return { selector: "", matchCount: 0, verified: false, unique: false, ancestorDepth: 0, truncated: false };
        let selector = selectorSegment(element);
        let match = selectorMatch(selector, element);
        if (match.unique) return { selector, ...match, ancestorDepth: 0, truncated: false };
        let current = element.parentElement;
        let parts = [selector];
        let maxDepth = INSPECTION_LIMITS.maxAncestorDepth;
        let seen = new Set();
        let addCandidate = (candidate, depth, truncated) => {
            if (seen.has(candidate)) return null;
            seen.add(candidate);
            const candidateMatch = selectorMatch(candidate, element);
            return { selector: candidate, ...candidateMatch, ancestorDepth: depth, truncated };
        };
        for (let depth = 1; current && current !== document.documentElement && depth <= maxDepth; depth += 1) {
            parts.unshift(selectorSegment(current));
            const candidate = parts.join(" > ");
            const info = addCandidate(candidate, depth, false);
            if (info?.unique) return info;
            if (info?.verified) { selector = info.selector; match = info; }
            if (current === document.body) break;
            current = current.parentElement;
        }
        // A depth-capped selector deliberately remains relative. It must never
        // be prefixed with `body >` unless the full chain actually reaches body.
        return { selector, ...match, ancestorDepth: Math.min(parts.length - 1, maxDepth), truncated: Boolean(current && current !== document.body) };
    }
    function selectorFor(element) { return selectorInfo(element).selector; }
    function safeAttributes(element) {
        const attributes = {};
        const allowedDataNames = new Set(["data-testid", "data-test", "data-role", "data-view", "data-component", "data-index"]);
        const allowedAriaNames = new Set(["aria-expanded", "aria-selected", "aria-controls", "aria-hidden", "aria-current"]);
        for (const attribute of element.attributes || []) {
            const name = attribute.name.toLowerCase(); if (SENSITIVE_ATTRIBUTE.test(name)) continue;
            const value = String(attribute.value || "");
            if (SENSITIVE_ATTRIBUTE.test(value)) continue;
            if (name === "id" || name === "class" || name === "role" || name === "title" || name === "itemprop" || name === "itemscope" || name === "itemtype" || allowedAriaNames.has(name) || allowedDataNames.has(name)) attributes[name] = sample(value, 120);
            else if (name === "href" || name === "src") { const safe = safeURL(attribute.value); if (safe) attributes[name] = safe; }
        }
        return attributes;
    }
    function nodeSummary(element, label) {
        const text = visibleText(element);
        const selector = selectorInfo(element);
        return { label, tag: element.tagName.toLowerCase(), selector: selector.selector, selectorMatchCount: selector.matchCount, selectorVerified: selector.verified, selectorUnique: selector.unique, selectorAncestorDepth: selector.ancestorDepth, selectorTruncated: selector.truncated, textSample: sample(text), textLength: text.length, attributes: safeAttributes(element), parent: element.parentElement ? { tag: element.parentElement.tagName.toLowerCase(), selector: selectorFor(element.parentElement), textSample: sample(visibleText(element.parentElement), 260) } : null, childTags: [...element.children].slice(0, 12).map((child) => child.tagName.toLowerCase()) };
    }
    function semanticRegions(maxResults = INSPECTION_LIMITS.maxSemanticRegions) {
        const hints = [["岗位名称与薪资", /薪资|职位|岗位/], ["工作地点、经验和学历", /经验|学历|地点|地址|城市/], ["岗位描述正文", /职位描述|岗位职责|工作内容|职位详情/], ["任职要求", /任职要求|职位要求|任职资格/], ["招聘者", /招聘者|招聘顾问|HR|人事/], ["公司信息", /公司|融资|规模|行业/], ["详细地址", /详细地址|工作地址|上班地址/], ["其他职位", /其他职位|相似职位|推荐职位/]];
        const results = [], seen = new Set(), walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT); let node;
        let scanned = 0;
        while ((node = walker.nextNode()) && scanned < INSPECTION_LIMITS.maxTextNodes && results.length < maxResults) {
            scanned += 1;
            const text = compactText(node.nodeValue); if (!text || text.length > 180) continue;
            for (const [label, pattern] of hints) {
                if (!pattern.test(text)) continue; let container = node.parentElement;
                while (container && container !== document.body) { const length = visibleText(container).length; if (length >= text.length && length <= 12000 && /^(section|article|main|div)$/i.test(container.tagName)) break; container = container.parentElement; }
                if (!container) continue; const key = `${label}:${selectorFor(container)}`;
                if (!seen.has(key)) { seen.add(key); results.push(nodeSummary(container, label)); }
            }
        }
        return results;
    }
    function measuredContainer(element, field) {
        const visible = visibleText(element), raw = compactText(element.textContent), style = window.getComputedStyle(element);
        const children = [...element.children].slice(0, INSPECTION_LIMITS.maxChildSummaries).map((child) => {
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
            const limited = elements.slice(0, INSPECTION_LIMITS.maxContainerCandidates);
            return { field, selector, count: elements.length, nodesTruncated: elements.length > limited.length, nodes: limited.map((element) => measuredContainer(element, field)) };
        });
    }
    function layoutSummary(element) {
        const rect = element.getBoundingClientRect();
        const style = window.getComputedStyle(element);
        return { x: Math.round(rect.x), y: Math.round(rect.y), width: Math.round(rect.width), height: Math.round(rect.height), overflow: style.overflow, scrollable: element.scrollHeight > element.clientHeight + 8 || element.scrollWidth > element.clientWidth + 8 };
    }
    function candidateContainerSummary(element, label, evidence) {
        return { ...measuredContainer(element, label), layout: layoutSummary(element), evidence };
    }
    function uniqueElements(elements) { return [...new Set(elements)].filter((element) => element instanceof Element); }
    function desktopPanelCandidates() {
        const roots = uniqueElements([...document.querySelectorAll("main, article, [role='main'], section")]);
        const detailPanels = roots.filter((element) => {
            const text = visibleText(element); const layout = layoutSummary(element);
            return text.length >= 80 && layout.width >= 240 && layout.height >= 180 && /职位|岗位|工作|公司|薪资/.test(text);
        }).slice(0, INSPECTION_LIMITS.maxContainerCandidates).map((element) => candidateContainerSummary(element, "desktop_detail_panel_candidate", ["visible main-like container", "contains job-related visible text"]));
        const jobLists = roots.filter((element) => {
            const layout = layoutSummary(element); const text = visibleText(element);
            return layout.scrollable && text.length >= 80 && /职位|岗位|薪资|公司/.test(text);
        }).slice(0, INSPECTION_LIMITS.maxContainerCandidates).map((element) => candidateContainerSummary(element, "desktop_job_list_candidate", ["scrollable container", "contains job-related visible text"]));
        return { detailPanels, jobLists };
    }
    function anchorCandidates(field, pattern) {
        const candidates = []; const seen = new Set();
        const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT); let node; let scanned = 0;
        while ((node = walker.nextNode()) && scanned < INSPECTION_LIMITS.maxTextNodes && candidates.length < INSPECTION_LIMITS.maxCandidatesPerField) {
            scanned += 1;
            const text = compactText(node.nodeValue);
            if (!text || text.length > 160 || !pattern.test(text)) continue;
            const anchor = node.parentElement;
            if (!anchor) continue;
            const container = [anchor, anchor.parentElement, anchor.parentElement?.parentElement].find((element) => element && /^(section|article|main|div|p|h[1-6])$/i.test(element.tagName)) || anchor;
            const key = selectorFor(container);
            if (!key || seen.has(key)) continue;
            seen.add(key);
            candidates.push({ anchorText: sample(text, 180), anchor: nodeSummary(anchor, `${field}_text_anchor`), container: measuredContainer(container, `${field}_candidate`), evidence: ["matched visible text anchor", "container selected from limited ancestor chain"] });
        }
        return candidates;
    }
    function headingCandidates() {
        return [...document.querySelectorAll("h1, h2, h3, h4")]
            .filter((element) => { const text = visibleText(element); return text.length > 0 && text.length <= 160; })
            .slice(0, INSPECTION_LIMITS.maxCandidatesPerField)
            .map((element) => ({ node: measuredContainer(element, "job_title_candidate"), evidence: ["visible heading", "not asserted to be current job title"] }));
    }
    function salaryCandidates() {
        const values = [...document.querySelectorAll("span, p, div")];
        const candidates = [];
        for (const element of values.slice(0, INSPECTION_LIMITS.maxTextNodes)) {
            if (candidates.length >= INSPECTION_LIMITS.maxCandidatesPerField) break;
            const text = visibleText(element);
            if (!text || text.length > 80 || !/(薪资|薪酬|面议|月薪|年薪|元\s*\/|[KkWw])/u.test(text)) continue;
            candidates.push({ node: measuredContainer(element, "salary_candidate"), evidence: ["visible salary-related text or unit", "does not require ASCII-only numeric text"] });
        }
        return candidates;
    }
    function desktopInspection() {
        const desktopRoute = location.hostname === "www.zhipin.com" && /^\/web\/geek\/jobs(?:\/|$)/.test(location.pathname);
        const fieldAnchors = {
            jobDescription: anchorCandidates("job_description", /职位描述|岗位职责|工作内容|职位详情|任职要求|职位要求|任职资格/),
            company: anchorCandidates("company", /公司介绍|公司信息|公司规模|所属行业|融资/),
            recruiter: anchorCandidates("recruiter", /招聘者|招聘顾问|招聘负责人|HR|人事/),
            workplace: anchorCandidates("workplace", /工作地址|上班地址|详细地址|地址/),
        };
        return {
            version: 1,
            context: { desktopJobsRoute: desktopRoute, host: location.hostname, pathname: location.pathname },
            limits: INSPECTION_LIMITS,
            containers: desktopPanelCandidates(),
            fields: { title: headingCandidates(), salary: salaryCandidates(), ...fieldAnchors },
            semanticRegions: semanticRegions(),
            notes: ["所有项目均为 DOM 候选证据，不代表已确认的桌面岗位字段。", "候选依据来自可见文本、有限祖先链与布局摘要；不会读取 Cookie、Token 或页面私有接口。"],
        };
    }
    function metaSummary() { return [...document.querySelectorAll("meta[name], meta[property], meta[itemprop]")].filter((meta) => !SENSITIVE_ATTRIBUTE.test(`${meta.name} ${meta.getAttribute("property")} ${meta.getAttribute("itemprop")}`)).slice(0, 80).map((meta) => ({ key: meta.getAttribute("name") || meta.getAttribute("property") || meta.getAttribute("itemprop"), content: sample(meta.content, 500) })); }
    function valueShape(value) { if (Array.isArray(value)) return { kind: "array", length: value.length, itemKinds: [...new Set(value.slice(0, 5).map((item) => typeof item))] }; if (value && typeof value === "object") return { kind: "object", keys: Object.keys(value).slice(0, 40) }; return { kind: typeof value, sample: sample(value, 180) }; }
    function structuredDataSummary() { const inspect = (type) => [...document.querySelectorAll(`script[type="${type}"]`)].map((script, index) => { try { return { index, format: type, ...valueShape(JSON.parse(script.textContent)) }; } catch (_) { return { index, format: type, parseError: true }; } }); return { jsonLD: inspect("application/ld+json"), embeddedJSON: inspect("application/json") }; }
    function inspectionData() {
        const bodyText = compactText(document.body?.innerText), raw = bodyText.slice(0, MAX_BODY_TEXT_LENGTH);
        const mainLikeElements = [...document.querySelectorAll("main, article, [role='main']")];
        return { reportVersion: 3, generatedAt: new Date().toISOString(), page: { url: reportURL(), hasQueryParameters: Boolean(location.search), title: compactText(document.title), readyState: document.readyState }, bodyText: raw, bodyTextLength: bodyText.length, bodyTextTruncated: bodyText.length > raw.length, pageStructure: { mainLikeElements: mainLikeElements.slice(0, INSPECTION_LIMITS.maxContainerCandidates).map((element) => nodeSummary(element, "main-like container")), mainLikeElementsTruncated: mainLikeElements.length > INSPECTION_LIMITS.maxContainerCandidates, anchoredContainers: anchoredContainers(), linkCount: document.links.length, imageCount: document.images.length }, desktopInspection: desktopInspection(), meta: metaSummary(), structuredData: structuredDataSummary(), notes: ["容器锚点来自本轮已确认的真实页面报告；不会把 reqular-box 的推荐岗位当作当前岗位。", "此报告基于生成时页面已渲染的公开 DOM；不会请求 BOSS 私有接口。", "选择器是现场 DOM 摘要，不保证跨页面或网站版本稳定。", "URL 查询参数、Cookie、Token、密码及疑似凭据属性不会导出。"] };
    }
    function diagnosticTextEvidence(container, pattern) {
        const matches = [];
        const walker = document.createTreeWalker(container, NodeFilter.SHOW_TEXT);
        let node; let scanned = 0;
        while ((node = walker.nextNode()) && scanned < INSPECTION_LIMITS.maxTextNodes && matches.length < 3) {
            scanned += 1;
            const text = compactText(node.nodeValue);
            if (!text || text.length > 180 || !pattern.test(text)) continue;
            if (node.parentElement) matches.push(nodeSummary(node.parentElement, "job_html_anchor"));
        }
        return matches;
    }
    function jobHTMLCandidate(container, depth) {
        const headings = [...container.querySelectorAll("h1, h2, h3")]
            .filter((element) => { const text = visibleText(element); return text.length > 0 && text.length <= 160; })
            .slice(0, 3)
            .map((element) => nodeSummary(element, "job_header_candidate"));
        const description = diagnosticTextEvidence(container, /职位描述|岗位职责|工作内容|职位详情|任职要求|职位要求|任职资格/);
        const recruiter = diagnosticTextEvidence(container, /招聘者|招聘顾问|招聘负责人|HR|人事/);
        const workplace = diagnosticTextEvidence(container, /工作地址|上班地址|详细地址|地址/);
        const evidence = { header: headings, description, recruiter, workplace };
        const missing = Object.entries(evidence).filter(([, values]) => values.length === 0).map(([key]) => key);
        const candidate = { depth, container: measuredContainer(container, "job_html_container_candidate"), evidence, missing, complete: missing.length === 0 };
        Object.defineProperty(candidate, "element", { value: container, enumerable: false });
        return candidate;
    }
    function jobHTMLContainerCandidates() {
        const anchor = document.querySelector("div.job-detail-body");
        if (!anchor) return { anchor: null, candidates: [] };
        const candidates = [];
        let current = anchor;
        // Do not fall back to body: this diagnostic must never export the
        // complete page merely because broad page-level text happens to match.
        for (let depth = 0; current && current !== document.body && current !== document.documentElement && depth <= INSPECTION_LIMITS.maxAncestorDepth; depth += 1) {
            candidates.push(jobHTMLCandidate(current, depth));
            current = current.parentElement;
        }
        return { anchor, candidates };
    }
    function sanitizeDiagnosticClone(clone) {
        clone.querySelectorAll("script, style, iframe, frame, frameset, object, embed, link, meta, form, input, textarea, select, option, button, video, audio, canvas").forEach((element) => element.remove());
        [clone, ...clone.querySelectorAll("*")].forEach((element) => {
            for (const attribute of [...element.attributes]) {
                const name = attribute.name.toLowerCase();
                const value = String(attribute.value || "");
                if (/^on/i.test(name) || name === "style" || name === "srcset" || name === "contenteditable" || SENSITIVE_ATTRIBUTE.test(name) || SENSITIVE_ATTRIBUTE.test(value)) {
                    element.removeAttribute(attribute.name);
                    continue;
                }
                if (name === "href" || name === "src" || name === "action") {
                    const safe = safeURL(value);
                    if (safe) element.setAttribute(attribute.name, safe);
                    else element.removeAttribute(attribute.name);
                    continue;
                }
                const structural = name === "id" || name === "class" || name === "role" || name === "title" || name === "itemprop" || name === "itemscope" || name === "itemtype" || ["aria-expanded", "aria-selected", "aria-controls", "aria-hidden", "aria-current", "data-testid", "data-test", "data-role", "data-view", "data-component", "data-index"].includes(name);
                if (!structural) element.removeAttribute(attribute.name);
            }
        });
        const walker = document.createTreeWalker(clone, NodeFilter.SHOW_TEXT);
        let node;
        while ((node = walker.nextNode())) {
            node.nodeValue = String(node.nodeValue || "")
                .replace(/\b1[3-9]\d{9}\b/g, "[redacted-phone]")
                .replace(/[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}/gi, "[redacted-email]");
        }
        return clone;
    }
    function jobHTMLSnapshot() {
        const { anchor, candidates } = jobHTMLContainerCandidates();
        if (!anchor) {
            return { ok: false, error: { code: "job_detail_anchor_not_found", message: "未找到 div.job-detail-body；未导出整页 HTML。", missing: ["job_detail_anchor"], candidates: [] } };
        }
        const selected = candidates.find((candidate) => candidate.complete);
        if (!selected) {
            const missing = [...new Set(candidates.flatMap((candidate) => candidate.missing))];
            return { ok: false, error: { code: "job_detail_container_incomplete", message: `未能确认同时包含岗位头部、JD、招聘者和地址的岗位容器；缺失：${missing.join("、") || "未知"}。未导出整页 HTML。`, missing, candidates } };
        }
        const clone = selected.element ? sanitizeDiagnosticClone(selected.element.cloneNode(true)) : null;
        if (!clone) {
            return { ok: false, error: { code: "job_detail_clone_failed", message: "岗位容器无法克隆；未导出 HTML。", missing: [], candidates } };
        }
        const html = [
            "<!doctype html>",
            "<!-- JobPipeline static DOM diagnostic snapshot. Scripts, active form data, credentials, query parameters, and media were removed. -->",
            "<html><head><meta charset=\"utf-8\"><title>JobPipeline Job DOM Diagnostic</title></head><body>",
            clone.outerHTML,
            "</body></html>",
        ].join("\n");
        return { ok: true, data: { version: 1, page: { url: reportURL(), title: compactText(document.title) }, selectedCandidate: selected, candidateCount: candidates.length, html } };
    }
    function responseShape(payload) {
        return { ok: payload?.ok === true, hasData: Object.prototype.hasOwnProperty.call(payload || {}, "data") && payload.data !== undefined, keys: Object.keys(payload || {}).slice(0, 12) };
    }
    function respond(sendResponse, branch, requestId, payload) {
        const response = { ...payload, contentDiagnostics: contentDiagnosticsSnapshot() };
        sendResponse(response);
        contentTrace("response_sent", { requestId, branch, ...responseShape(response) });
    }
    browser.runtime.onMessage.addListener((request, _sender, sendResponse) => {
        const requestId = diagnosticRequestId(request?.requestId);
        const type = typeof request?.type === "string" ? request.type : "unknown";
        contentDiagnostics.messageCount += 1;
        contentTrace("message_received", { requestId, type });
        try {
            if (type === "jobPipeline.debugPing") {
                contentTrace("branch_entered", { requestId, branch: "debugPing" });
                respond(sendResponse, "debugPing", requestId, { ok: true, data: { alive: true, readyState: document.readyState } });
            } else if (type === "jobPipeline.readJob") {
                contentTrace("branch_entered", { requestId, branch: "readJob" });
                respond(sendResponse, "readJob", requestId, { ok: true, data: jobData() });
            } else if (type === "jobPipeline.waitForJob") {
                contentTrace("branch_entered", { requestId, branch: "waitForJob" });
                waitForJobContainer(request.timeoutMs)
                    .then((diagnostics) => respond(sendResponse, "waitForJob", requestId, { ok: true, data: diagnostics }))
                    .catch((error) => respond(sendResponse, "waitForJob", requestId, { ok: false, code: error.code || "job_not_ready", error: error.message || String(error), diagnostics: { ...domDiagnostics(), evidence: error.evidence || null }, stack: error.stack || null }));
                return true;
            } else if (type === "jobPipeline.diagnostics") {
                contentTrace("branch_entered", { requestId, branch: "diagnostics" });
                respond(sendResponse, "diagnostics", requestId, { ok: true, data: domDiagnostics() });
            } else if (type === "jobPipeline.inspectPage") {
                contentTrace("branch_entered", { requestId, branch: "inspectPage" });
                respond(sendResponse, "inspectPage", requestId, { ok: true, data: inspectionData() });
            } else if (type === "jobPipeline.inspectJobHTML") {
                contentTrace("branch_entered", { requestId, branch: "inspectJobHTML" });
                const snapshot = jobHTMLSnapshot();
                respond(sendResponse, "inspectJobHTML", requestId, snapshot.ok ? snapshot : { ok: false, error: snapshot.error.message, diagnostics: snapshot.error });
            } else {
                contentTrace("branch_entered", { requestId, branch: "unsupported" });
                respond(sendResponse, "unsupported", requestId, { ok: false, error: "不支持的扩展消息。" });
            }
        } catch (error) {
            const message = error?.message || String(error);
            contentTrace("handler_failed", { requestId, type, error: String(message).slice(0, 240) });
            try {
                respond(sendResponse, "handler_error", requestId, { ok: false, error: `页面读取失败：${message}`, diagnostics: domDiagnostics(), stack: error.stack || null });
            } catch (responseError) {
                contentTrace("response_failed", { requestId, type, error: String(responseError?.message || responseError).slice(0, 240) });
            }
        }
        return false;
    });
    contentDiagnostics.listenerRegistered = true;
    contentTrace("listener_registered", { readyState: typeof document === "undefined" ? null : document.readyState });
    if (typeof module !== "undefined" && module.exports) {
        module.exports = { jobData, parseDesktopJob, preservedText, companyFacts, requirementTexts, shortCompanyName, finalizeResult, inspectionData, selectorInfo, jobHTMLSnapshot };
    }
})();
