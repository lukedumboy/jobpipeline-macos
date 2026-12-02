(() => {
    const MAX_ERROR_LENGTH = 240;

    class PageMessageError extends Error {
        constructor(code, message, details = {}) {
            super(message);
            this.name = "PageMessageError";
            this.code = code;
            this.details = details;
        }
    }

    function safeError(error) {
        return String(error?.message || error || "unknown error")
            .replace(/https?:\/\/[^\s]+/gi, "[url]")
            .slice(0, MAX_ERROR_LENGTH);
    }

    function tabContext(tab) {
        let url;
        try { url = new URL(tab?.url || ""); } catch (_) { return { tabId: tab?.id ?? null, urlValid: false }; }
        return { tabId: tab?.id ?? null, hostname: url.hostname, pathname: url.pathname, urlValid: true };
    }

    function responseSummary(response) {
        const isObject = Boolean(response) && typeof response === "object" && !Array.isArray(response);
        return {
            responseType: response === null ? "null" : Array.isArray(response) ? "array" : typeof response,
            topLevelKeys: isObject ? Object.keys(response).slice(0, 20) : [],
            ok: isObject && typeof response.ok === "boolean" ? response.ok : null,
            hasData: isObject && Object.prototype.hasOwnProperty.call(response, "data") && response.data !== undefined,
            error: isObject && response.error ? safeError(response.error) : null,
        };
    }

    // FNV-1a is used only to detect accidental truncation or corruption while
    // a snapshot crosses the extension boundary. It is not a security hash.
    function domChecksum(text) {
        let hash = 0x811c9dc5;
        for (let index = 0; index < text.length; index += 1) {
            hash ^= text.charCodeAt(index);
            hash = Math.imul(hash, 0x01000193);
        }
        return (hash >>> 0).toString(16).padStart(8, "0");
    }

    async function activeBossTab({ browserAPI, type, requestId, record = () => {}, now = () => Date.now() }) {
        const startedAt = now();
        let tab;
        try {
            const tabs = await browserAPI.tabs.query({ active: true, currentWindow: true });
            tab = tabs?.[0];
        } catch (error) {
            record("active_tab_failed", { requestId, type, error: safeError(error), elapsedMs: now() - startedAt });
            throw new PageMessageError("active_tab_unavailable", "无法取得当前 Safari 标签页。", { cause: safeError(error) });
        }
        const context = tabContext(tab);
        if (!context.urlValid || context.tabId === null) {
            record("active_tab_invalid", { requestId, type, ...context, elapsedMs: now() - startedAt });
            throw new PageMessageError("active_tab_unavailable", "无法取得当前页面 URL。", context);
        }
        if (context.hostname !== "zhipin.com" && !context.hostname.endsWith(".zhipin.com")) {
            record("active_tab_unauthorized", { requestId, type, ...context, elapsedMs: now() - startedAt });
            throw new PageMessageError("active_tab_unauthorized", "未授权访问当前网站：请在 BOSS 直聘岗位页面使用扩展。", context);
        }
        return { tab, context, startedAt };
    }

    function directDOMScript(includeHTML) {
        return `(() => {
            const root = document.documentElement;
            const html = root ? root.outerHTML : "";
            const description = document.querySelector(".job-detail-body p.desc");
            return {
                title: String(document.title || ""),
                baseURL: location.origin + location.pathname,
                domCharacterLength: html.length,
                domChecksum: (() => {
                    let hash = 0x811c9dc5;
                    for (let index = 0; index < html.length; index += 1) {
                        hash ^= html.charCodeAt(index);
                        hash = Math.imul(hash, 0x01000193);
                    }
                    return (hash >>> 0).toString(16).padStart(8, "0");
                })(),
                hasJobDetailBody: Boolean(document.querySelector("div.job-detail-body")),
                visibleDescription: description ? String(description.innerText || "") : null,
                descriptionTextContent: description ? String(description.textContent || "") : null,
                html: ${includeHTML ? "html" : "null"}
            };
        })();`;
    }

    async function readCurrentPageDOM({ browserAPI, requestId, includeHTML = false, record = () => {}, now = () => Date.now() }) {
        const type = includeHTML ? "jobPipeline.directDOMExport" : "jobPipeline.directDOMProbe";
        const { tab, context, startedAt } = await activeBossTab({ browserAPI, type, requestId, record, now });
        if (typeof browserAPI.tabs.executeScript !== "function") {
            record("direct_dom_api_unavailable", { requestId, type, ...context, elapsedMs: now() - startedAt });
            throw new PageMessageError("execute_script_unavailable", "当前 Safari 扩展环境不提供 tabs.executeScript。", context);
        }
        record("direct_dom_execute_started", { requestId, type, ...context, includeHTML });
        let results;
        try {
            results = await browserAPI.tabs.executeScript(tab.id, { code: directDOMScript(includeHTML) });
        } catch (error) {
            record("direct_dom_execute_failed", { requestId, type, ...context, error: safeError(error), elapsedMs: now() - startedAt });
            throw new PageMessageError("execute_script_failed", "Safari 无法在当前页面执行独立 DOM 读取。", { cause: safeError(error), ...context });
        }
        const data = Array.isArray(results) ? results[0] : undefined;
        const summary = responseSummary(data);
        record("direct_dom_execute_finished", { requestId, type, ...context, ...summary, resultCount: Array.isArray(results) ? results.length : null, elapsedMs: now() - startedAt });
        if (!data || typeof data !== "object") throw new PageMessageError("execute_script_invalid_result", "Safari 未返回可用的 DOM 读取结果。", { ...context, ...summary });
        if (!Number.isInteger(data.domCharacterLength) || typeof data.domChecksum !== "string") throw new PageMessageError("execute_script_missing_integrity", "Safari 返回的 DOM 摘要缺少长度或校验值。", { ...context, ...summary });
        if (includeHTML && typeof data.html !== "string") throw new PageMessageError("execute_script_missing_html", "Safari 返回了页面摘要，但未返回完整 HTML。", { ...context, ...summary });
        return data;
    }

    async function requestPageData({ browserAPI, type, requestId, record = () => {}, now = () => Date.now() }) {
        const { tab, context, startedAt } = await activeBossTab({ browserAPI, type, requestId, record, now });

        record("send_started", { requestId, type, ...context });
        let response;
        try {
            response = await browserAPI.tabs.sendMessage(tab.id, { type, requestId });
        } catch (error) {
            record("send_rejected", { requestId, type, ...context, error: safeError(error), elapsedMs: now() - startedAt });
            throw new PageMessageError("message_rejected", "无法联系页面脚本。请确认 Safari 已允许此扩展访问 zhipin.com，然后刷新页面重试。", { cause: safeError(error), ...context });
        }

        const summary = responseSummary(response);
        record("response_received", { requestId, type, ...context, ...summary, elapsedMs: now() - startedAt, contentDiagnostics: response?.contentDiagnostics || null });
        if (response === undefined) throw new PageMessageError("response_undefined", "页面脚本没有返回响应。可能尚未注入或页面正在刷新。", { ...context, ...summary });
        if (!response || typeof response !== "object" || Array.isArray(response)) throw new PageMessageError("response_invalid", "页面脚本返回了无效响应类型。", { ...context, ...summary });
        if (response.ok === false) throw new PageMessageError("response_error", response.error || "页面脚本返回了失败状态。", { ...context, ...summary, diagnostics: response.diagnostics || null });
        if (response.ok !== true) throw new PageMessageError("response_missing_ok", "页面脚本响应缺少 ok 状态。", { ...context, ...summary });
        if (!Object.prototype.hasOwnProperty.call(response, "data") || response.data === undefined) throw new PageMessageError("response_missing_data", "页面脚本响应成功但未包含数据。", { ...context, ...summary });
        return response.data;
    }

    const api = { PageMessageError, requestPageData, readCurrentPageDOM, responseSummary, safeError, domChecksum };
    globalThis.JobPipelinePopupMessaging = api;
    if (typeof module !== "undefined" && module.exports) module.exports = api;
})();
