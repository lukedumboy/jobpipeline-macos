(() => {
    const schemaVersion = "1.0";
    const fieldPaths = [
        "job.title", "job.salary_text", "job.location_text", "job.experience_text", "job.education_text", "job.description", "job.page_tags",
        "company.name", "company.short_name", "company.size_text", "company.industry_text", "company.financing_text",
        "recruiter.name", "recruiter.title", "recruiter.company_text", "workplace.address_text",
    ];

    function nullableText(value) { const text = String(value || "").replace(/\s+/g, " ").trim(); return text || null; }
    function elementText(element) { return nullableText(element?.innerText ?? element?.textContent); }
    function isTruncatedDisplayText(value) {
        const text = nullableText(value);
        return Boolean(text && /(?:\.\.\.|…)\s*$/.test(text));
    }
    function completeElementText(element) {
        const title = nullableText(element?.getAttribute?.("title"));
        if (title && !isTruncatedDisplayText(title)) return { value: title, truncated: false };

        const visibleText = elementText(element);
        if (visibleText && !isTruncatedDisplayText(visibleText)) return { value: visibleText, truncated: false };
        return { value: null, truncated: Boolean(title || visibleText) };
    }
    function firstCompleteElementText(elements) {
        let sawTruncatedText = false;
        for (const element of elements) {
            const candidate = completeElementText(element);
            if (candidate.value) return candidate;
            sawTruncatedText ||= candidate.truncated;
        }
        return { value: null, truncated: sawTruncatedText };
    }
    function emptyResult(status = "error", errors = [], sourceURL = null) {
        return {
            job: { title: null, salary_text: null, location_text: null, experience_text: null, education_text: null, description: null, page_tags: null },
            company: { name: null, short_name: null, size_text: null, industry_text: null, financing_text: null },
            recruiter: { name: null, title: null, company_text: null },
            workplace: { address_text: null },
            metadata: { source_url: sourceURL, extracted_at: new Date().toISOString(), status, schema_version: schemaVersion, missing_fields: [...fieldPaths], errors: [...errors] },
        };
    }
    function finalizeResult(result) {
        result.metadata.missing_fields = fieldPaths.filter((path) => path.split(".").reduce((value, key) => value?.[key], result) == null);
        const hasValidJobContent = Boolean(result.job.title || result.job.salary_text || result.job.description || result.company.name || result.company.short_name);
        const hasCoreFields = Boolean(result.job.title && result.job.salary_text && result.job.location_text && result.job.experience_text && result.job.education_text && result.job.description && result.company.name);
        result.metadata.status = hasCoreFields ? "success" : hasValidJobContent ? "partial" : "error";
        if (!hasValidJobContent) result.metadata.errors.push("no_verified_job_fields");
        return result;
    }
    function safeURL(href, baseURL) {
        try {
            const url = new URL(href, baseURL);
            ["sid", "securityId", "_security_check", "date8", "openWeapp", "fromSource"].forEach((key) => url.searchParams.delete(key));
            return `${url.origin}${url.pathname}${url.search}`;
        } catch (_) { return null; }
    }
    function jobIDFromHref(href, baseURL) {
        try {
            const pathname = new URL(href, baseURL).pathname;
            return pathname.match(/\/job_detail\/([^/.]+)\.html$/i)?.[1] || null;
        } catch (_) { return null; }
    }
    function detailJobID(detail, baseURL) {
        const ids = [...detail.querySelectorAll('a[href*="/job_detail/"]')]
            .map((link) => jobIDFromHref(link.getAttribute("href"), baseURL))
            .filter(Boolean);
        const uniqueIDs = [...new Set(ids)];
        return { id: uniqueIDs.length === 1 ? uniqueIDs[0] : null, ambiguous: uniqueIDs.length > 1 };
    }
    function requirements(elements) {
        let location = null, experience = null, education = null;
        for (const element of elements) {
            const value = elementText(element);
            if (!value) continue;
            if (!experience && /(?:经验不限|应届|\d+(?:-\d+|\+)?年|\d+年以上)/.test(value)) experience = value;
            else if (!education && /(?:学历不限|高中|中专|大专|本科|硕士|博士)/.test(value)) education = value;
            else if (!location) location = value;
        }
        return { location, experience, education };
    }
    function recruiterInfo(value) {
        const parts = String(value || "").split(/[·•|｜]/).map(nullableText).filter(Boolean);
        const company = parts[0] || null;
        return {
            company: company && !isTruncatedDisplayText(company) ? company : null,
            title: parts.slice(1).join(" · ") || null,
            companyTruncated: Boolean(company && isTruncatedDisplayText(company)),
        };
    }
    function recruiterName(element) {
        const textNodes = [...(element?.childNodes || [])]
            .filter((node) => node.nodeType === Node.TEXT_NODE)
            .map((node) => nullableText(node.nodeValue))
            .filter(Boolean);
        return textNodes[0] || elementText(element);
    }
    function decodeDesktopSalary(value) {
        const source = nullableText(value);
        if (!source) return { value: null, error: null };
        let hasUnknownPrivateUseCharacter = false;
        const decoded = [...source].map((character) => {
            const codePoint = character.codePointAt(0);
            if (codePoint >= 0xE031 && codePoint <= 0xE03A) return String(codePoint - 0xE031);
            if (codePoint >= 0xE000 && codePoint <= 0xF8FF) {
                hasUnknownPrivateUseCharacter = true;
                return character;
            }
            return character;
        }).join("");
        return hasUnknownPrivateUseCharacter
            ? { value: null, error: "desktop_salary_decode_failed" }
            : { value: decoded, error: null };
    }
    function standaloneSourceURL(documentSnapshot, baseURL) {
        const canonicalHref = documentSnapshot.querySelector('link[rel="canonical"]')?.getAttribute("href") || null;
        const source = canonicalHref || baseURL;
        try {
            const url = new URL(source, baseURL);
            if (/^\/job_detail\/[^/.]+\.html$/i.test(url.pathname)) return `${url.origin}${url.pathname}`;
        } catch (_) {
            // Fall through to the normal, query-filtered URL handling below.
        }
        return safeURL(source, baseURL);
    }
    function standaloneDescriptionElement(documentSnapshot) {
        const sections = [...documentSnapshot.querySelectorAll(".job-detail > .job-detail-section")];
        const descriptionSection = sections.find((section) => /(?:职位描述|岗位职责|工作内容)/.test(elementText(section.querySelector("h1, h2, h3, .job-sec-title")) || ""));
        return descriptionSection?.querySelector(".job-sec-text")
            || documentSnapshot.querySelector(".job-detail > .job-detail-section > .job-sec-text");
    }
    function standaloneRecruiterName(recruiter) {
        const name = elementText(recruiter?.querySelector(".name, h1, h2, h3")) || recruiterName(recruiter);
        return nullableText(name?.replace(/(?:刚刚活跃|活跃中|在线)\s*$/g, ""));
    }
    function standaloneCompany(documentSnapshot) {
        const company = documentSnapshot.querySelector(".sider-company .company-info");
        const business = documentSnapshot.querySelector(".job-detail-company .business-info-box li.company-name");
        const businessName = nullableText([...(business?.childNodes || [])]
            .filter((node) => node.nodeType === 3)
            .map((node) => node.nodeValue || "").join(" "));
        const businessTruncated = Boolean(businessName && isTruncatedDisplayText(businessName));
        const cardName = completeElementText(company?.querySelector(".name, h2, h3, a"));
        const name = businessName && !businessTruncated ? businessName : cardName.value;
        const details = [...(company?.querySelectorAll(".company-info li, .company-stat li, .company-tag, .company-label") || [])].map(elementText).filter(Boolean);
        return {
            name,
            nameSource: businessName && !businessTruncated ? "business_registration" : null,
            size: details.find((value) => /(?:\d+(?:-\d+|\+)?人|少于\d+人|\d+人以下)/.test(value)) || null,
            industry: details.find((value) => /(?:互联网|计算机|软件|人工智能|电子商务|企业服务|金融|医疗|教育|制造|通信|招聘)/.test(value)) || null,
            financing: details.find((value) => /(?:未融资|天使轮|A轮|B轮|C轮|D轮|已上市|不需要融资)/.test(value)) || null,
            nameTruncated: !name && (businessTruncated || cardName.truncated),
        };
    }
    function fillEmbeddedDetailFields(result, detail, visibleDescription) {
        result.job.title = elementText(detail.querySelector(".job-detail-header .job-name"));
        // Preserve private-use glyphs verbatim; do not turn unknown font glyphs
        // into guessed numeric salary text.
        const salary = decodeDesktopSalary(elementText(detail.querySelector(".job-detail-header .job-salary")));
        result.job.salary_text = salary.value;
        if (salary.error) result.metadata.errors.push(salary.error);
        const parsedRequirements = requirements([...detail.querySelectorAll(".job-detail-header .tag-list li")]);
        result.job.location_text = parsedRequirements.location;
        result.job.experience_text = parsedRequirements.experience;
        result.job.education_text = parsedRequirements.education;
        const tags = [...detail.querySelectorAll(".job-detail-body .job-label-list li")].map(elementText).filter(Boolean);
        result.job.page_tags = tags.length ? tags : null;
        if (typeof visibleDescription === "string" && nullableText(visibleDescription)) result.job.description = visibleDescription;
        else if (detail.querySelector(".job-detail-body p.desc")) result.metadata.errors.push("desktop_description_visibility_unverified");

        const recruiter = detail.querySelector(".job-boss-info");
        result.recruiter.name = recruiterName(recruiter?.querySelector(".name"));
        const recruiterInfoText = completeElementText(recruiter?.querySelector(".boss-info-attr"));
        const parsedRecruiter = recruiterInfo(recruiterInfoText.value || elementText(recruiter?.querySelector(".boss-info-attr")));
        result.recruiter.company_text = parsedRecruiter.company;
        result.recruiter.title = parsedRecruiter.title;
        if (recruiterInfoText.truncated || parsedRecruiter.companyTruncated) result.metadata.errors.push("desktop_recruiter_company_truncated");
        result.workplace.address_text = elementText(detail.querySelector(".job-address-desc"));
    }
    function companyBannerName(documentSnapshot) {
        return firstCompleteElementText([
            documentSnapshot.querySelector(".company-banner .info-primary .info .name h1"),
            documentSnapshot.querySelector(".company-position-box .company-banner .company-name"),
            documentSnapshot.querySelector(".company-position-box .company-banner .name"),
            documentSnapshot.querySelector(".company-position-box .company-banner h1"),
            documentSnapshot.querySelector(".company-position-box .company-header .company-name"),
            documentSnapshot.querySelector(".company-position-box .company-header .name"),
        ]);
    }
    function companyNamesAgree(recruiterCompany, bannerCompany) {
        return recruiterCompany === bannerCompany || bannerCompany === `${recruiterCompany}招聘`;
    }
    function parseCompanyPositionsJob(documentSnapshot, { baseURL, visibleDescription }) {
        const activeCard = documentSnapshot.querySelector(".company-position-box .position-job-list li.job-card-box.active");
        if (!activeCard) return emptyResult("error", ["desktop_company_active_job_not_found"], safeURL(baseURL, baseURL));
        const detail = documentSnapshot.querySelector(".position-job-content .job-detail-box");
        if (!detail) return emptyResult("error", ["desktop_company_job_detail_not_found"], safeURL(baseURL, baseURL));

        const activeJobLink = activeCard.querySelector("a.job-name[href]")?.getAttribute("href") || null;
        const detailJobLink = detail.querySelector(".more-job-btn[href]")?.getAttribute("href") || null;
        const activeJobID = jobIDFromHref(activeJobLink, baseURL);
        const detailJobIdentifier = jobIDFromHref(detailJobLink, baseURL);
        if (!activeJobID || !detailJobIdentifier || activeJobID !== detailJobIdentifier) {
            return emptyResult("error", ["desktop_job_identity_mismatch"], safeURL(detailJobLink || activeJobLink || baseURL, baseURL));
        }

        const result = emptyResult("error", [], safeURL(detailJobLink, baseURL));
        fillEmbeddedDetailFields(result, detail, visibleDescription);
        const banner = companyBannerName(documentSnapshot);
        if (!banner.value) {
            result.metadata.errors.push(banner.truncated ? "desktop_company_name_truncated" : "desktop_company_banner_not_found");
        }
        const recruiterCompany = result.recruiter.company_text;
        if (!recruiterCompany) {
            return emptyResult("error", ["desktop_recruiter_company_not_found"], safeURL(detailJobLink, baseURL));
        }
        if (banner.value && !companyNamesAgree(recruiterCompany, banner.value)) {
            return emptyResult("error", ["desktop_company_identity_mismatch"], safeURL(detailJobLink, baseURL));
        }
        result.company.name = recruiterCompany;
        return finalizeResult(result);
    }
    function parseStandaloneJob(documentSnapshot, { baseURL, visibleDescription }) {
        const primary = documentSnapshot.querySelector(".job-primary");
        if (!primary) return emptyResult("error", ["desktop_standalone_primary_not_found"], standaloneSourceURL(documentSnapshot, baseURL));

        const result = emptyResult("error", [], standaloneSourceURL(documentSnapshot, baseURL));
        result.job.title = elementText(primary.querySelector(".name h1"));
        const salary = decodeDesktopSalary(elementText(primary.querySelector(".salary")));
        result.job.salary_text = salary.value;
        if (salary.error) result.metadata.errors.push(salary.error);
        result.job.location_text = elementText(primary.querySelector(".text-city"));
        result.job.experience_text = elementText(primary.querySelector(".text-experiece"));
        result.job.education_text = elementText(primary.querySelector(".text-degree"));

        const description = standaloneDescriptionElement(documentSnapshot);
        if (typeof visibleDescription === "string" && nullableText(visibleDescription)) result.job.description = visibleDescription;
        else if (description) result.metadata.errors.push("desktop_description_visibility_unverified");

        const recruiter = documentSnapshot.querySelector(".job-detail > .job-detail-section > .job-boss-info");
        result.recruiter.name = standaloneRecruiterName(recruiter);
        result.recruiter.title = elementText(recruiter?.querySelector(".job-boss-title, .job-boss-info-title, .info-append, .title"));
        result.workplace.address_text = elementText(documentSnapshot.querySelector(".job-location .location-address"));
        const company = standaloneCompany(documentSnapshot);
        result.company.name = company.name;
        if (company.nameSource) result.metadata.company_name_source = company.nameSource;
        result.company.size_text = company.size;
        result.company.industry_text = company.industry;
        result.company.financing_text = company.financing;
        if (company.nameTruncated) result.metadata.errors.push("desktop_company_name_truncated");
        return finalizeResult(result);
    }
    function parseDesktopJob(rawHTML, { baseURL = null, visibleDescription = null } = {}) {
        if (typeof rawHTML !== "string" || !rawHTML) return emptyResult("error", ["desktop_raw_html_missing"]);
        if (typeof DOMParser === "undefined") return emptyResult("error", ["desktop_parser_unavailable"]);
        const documentSnapshot = new DOMParser().parseFromString(rawHTML, "text/html");
        if (documentSnapshot.querySelector(".company-position-box .position-job-list li.job-card-box")) {
            return parseCompanyPositionsJob(documentSnapshot, { baseURL, visibleDescription });
        }
        const detail = documentSnapshot.querySelector("div.job-detail-box");
        if (!detail) {
            if (documentSnapshot.querySelector(".job-primary")) return parseStandaloneJob(documentSnapshot, { baseURL, visibleDescription });
            return emptyResult("error", ["desktop_job_detail_not_found"], safeURL(baseURL, baseURL));
        }
        const activeCard = documentSnapshot.querySelector("div.job-card-wrap.active");
        if (!activeCard) return emptyResult("error", ["desktop_active_job_not_found"], safeURL(baseURL, baseURL));

        const activeJobLink = activeCard.querySelector("a.job-name[href]")?.getAttribute("href") || null;
        const activeJobID = jobIDFromHref(activeJobLink, baseURL);
        const detailIdentity = detailJobID(detail, baseURL);
        const detailJobIdentifier = detailIdentity.id;
        const detailTitle = elementText(detail.querySelector(".job-detail-header .job-name"));
        const activeTitle = elementText(activeCard.querySelector("a.job-name"));
        const titlesMatch = Boolean(detailTitle && activeTitle && detailTitle === activeTitle);
        const idsMatch = Boolean(activeJobID && detailJobIdentifier && activeJobID === detailJobIdentifier);
        const idsConflict = Boolean(activeJobID && detailJobIdentifier && activeJobID !== detailJobIdentifier);
        if (detailIdentity.ambiguous || idsConflict || (!idsMatch && !titlesMatch)) return emptyResult("error", ["desktop_job_identity_mismatch"], safeURL(baseURL, baseURL));

        const result = emptyResult("error", [], safeURL(activeJobLink, baseURL) || safeURL(baseURL, baseURL));
        fillEmbeddedDetailFields(result, detail, visibleDescription);
        const companyName = firstCompleteElementText([
            activeCard.querySelector(".boss-name"),
            activeCard.querySelector("a.boss-info[href]"),
        ]);
        result.company.name = companyName.value;
        if (companyName.truncated) result.metadata.errors.push("desktop_company_name_truncated");
        return finalizeResult(result);
    }

    const api = { parseDesktopJob, decodeDesktopSalary };
    globalThis.JobPipelineDesktopParser = api;
    if (typeof module !== "undefined" && module.exports) module.exports = api;
})();
