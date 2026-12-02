const NATIVE_APP_ID = "com.example.JobPipeline";
const BRIDGE_URL = "http://127.0.0.1:3333/internal/result";
const STATE_URL = "http://127.0.0.1:3333/internal/state";
const SAFARI_PROBE_RESULT_URL = "http://127.0.0.1:3333/internal/diagnostics/safari-probe/result";
const ALLOWED_HOSTS = new Set(["zhipin.com"]);
const activeRequestIds = new Set();
const workerInstanceId = typeof crypto?.randomUUID === "function"
    ? crypto.randomUUID()
    : `worker-${Date.now()}-${Math.random().toString(16).slice(2)}`;
let port;
let nativeReconnectScheduled = false;

function allowedBossURL(value) {
    try { const url = new URL(value); return url.protocol === "https:" && (ALLOWED_HOSTS.has(url.hostname) || url.hostname.endsWith(".zhipin.com")); }
    catch (_) { return false; }
}
function errorResult(requestId, code, message) { return { requestId, ok: false, error: { code, message } }; }
function tabDiagnostics(tab, pageType = "page_read_error") {
    let pathname = null;
    try { pathname = new URL(tab?.url || "https://invalid.example").pathname; } catch (_) {}
    return {
        pageType,
        pathname,
        title: String(tab?.title || "").replace(/\s+/g, " ").trim().slice(0, 160) || null,
    };
}
function verificationDiagnostics(tab) {
    try {
        const url = new URL(tab?.url || "https://invalid.example");
        const hostname = url.hostname.toLowerCase();
        const isBossHost = hostname === "zhipin.com" || hostname.endsWith(".zhipin.com");
        const isVerificationRoute = isBossHost && (
            (hostname === "m.zhipin.com" && url.pathname === "/web/passport/zp/verify.html") ||
            /\/(?:security|verify|captcha|challenge)(?:[/.]|$)/i.test(url.pathname)
        );
        if (!isVerificationRoute) return null;
        return tabDiagnostics(tab, "security_verification");
    } catch (_) { return null; }
}
function finalURLState(tab) {
    return verificationDiagnostics(tab) ? "security_verification_required" : "page_read_error";
}
async function returnResult(payload) {
    try {
        const response = await fetch(BRIDGE_URL, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(payload) });
        if (!response.ok) throw new Error(`bridge returned HTTP ${response.status}`);
    } catch (error) { console.error("JobPipeline bridge callback failed", payload.requestId, error); }
}
async function reportState(requestId, state, detail = "") { try { await fetch(STATE_URL, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ requestId, state, detail }) }); } catch (error) { console.warn("JobPipeline bridge state callback failed", requestId, error); } }
async function returnSafariProbePong(requestId) {
    try {
        const response = await fetch(SAFARI_PROBE_RESULT_URL, {
            method: "POST",
            headers: { "content-type": "application/json" },
            body: JSON.stringify({ requestId, workerInstanceId }),
        });
        if (!response.ok) throw new Error(`probe bridge returned HTTP ${response.status}`);
        console.log("[JobPipeline probe]", requestId, "worker_pong sent", workerInstanceId);
    } catch (error) {
        console.warn("[JobPipeline probe]", requestId, "worker_pong failed", error);
    }
}
function probe(request) {
    const requestId = request?.requestId;
    if (!requestId) {
        console.warn("[JobPipeline probe] ignored message without requestId");
        return;
    }
    console.log("[JobPipeline probe]", requestId, "received", workerInstanceId);
    void returnSafariProbePong(requestId);
}
function waitForLoad(tabId, timeoutMs = 20000) {
    return new Promise((resolve, reject) => {
        const timer = setTimeout(() => { browser.tabs.onUpdated.removeListener(listener); reject(new Error("页面加载超时")); }, timeoutMs);
        function listener(id, changes) { if (id === tabId && changes.status === "complete") { clearTimeout(timer); browser.tabs.onUpdated.removeListener(listener); resolve(); } }
        browser.tabs.onUpdated.addListener(listener);
        browser.tabs.get(tabId).then((tab) => { if (tab.status === "complete") listener(tabId, { status: "complete" }); }).catch(reject);
    });
}
async function extract(request) {
    if (!request?.requestId || !allowedBossURL(request.url)) return returnResult(errorResult(request?.requestId || null, "invalid_url", "只允许读取 https://*.zhipin.com 岗位链接。"));
    if (activeRequestIds.has(request.requestId)) return reportState(request.requestId, "duplicate_ignored");
    activeRequestIds.add(request.requestId);
    let tab;
    let failed = false;
    let securityVerificationDetected = false;
    try {
        console.log("[JobPipeline native]", request.requestId, "extension_received");
        void reportState(request.requestId, "extension_received");
        console.log("[JobPipeline extract]", request.requestId, "tabs.create start");
        tab = await browser.tabs.create({ url: request.url, active: false });
        console.log("[JobPipeline extract]", request.requestId, "tabs.create end", tab?.id ?? null);
        console.log("[JobPipeline extract]", request.requestId, "waitForLoad start", tab?.id ?? null);
        await waitForLoad(tab.id);
        console.log("[JobPipeline extract]", request.requestId, "waitForLoad end", tab?.id ?? null);
        const loadedTab = await browser.tabs.get(tab.id).catch(() => tab);
        const finalDiagnostics = verificationDiagnostics(loadedTab);
        if (finalDiagnostics) {
            securityVerificationDetected = true;
            throw Object.assign(new Error("BOSS 页面要求安全验证。请在 Safari 中完成验证后重新提交岗位链接。"), {
                code: "security_verification_required",
                diagnostics: finalDiagnostics,
            });
        }
        console.log("[JobPipeline extract]", request.requestId, "waitForJob start", tab?.id ?? null);
        let ready;
        try {
            ready = await browser.tabs.sendMessage(tab.id, { type: "jobPipeline.waitForJob", timeoutMs: 20_000 });
        } catch (error) {
            const finalTab = await browser.tabs.get(tab.id).catch(() => null);
            const code = finalURLState(finalTab);
            if (code === "security_verification_required") securityVerificationDetected = true;
            throw Object.assign(new Error(code === "security_verification_required" ? "BOSS 页面要求安全验证。请在 Safari 中完成验证后重新提交岗位链接。" : "无法与页面提取脚本通信。"), {
                code,
                diagnostics: code === "security_verification_required" ? verificationDiagnostics(finalTab) : finalTab ? tabDiagnostics(finalTab) : null,
                cause: error,
            });
        }
        console.log("[JobPipeline extract]", request.requestId, "waitForJob end", tab?.id ?? null, ready?.ok ?? null);
        if (!ready?.ok) {
            if (ready?.code === "security_verification_required") {
                securityVerificationDetected = true;
                const finalTab = await browser.tabs.get(tab.id).catch(() => null);
                throw Object.assign(new Error("BOSS 页面要求安全验证。请在 Safari 中完成验证后重新提交岗位链接。"), {
                    code: "security_verification_required",
                    diagnostics: verificationDiagnostics(finalTab) || { pageType: "security_verification" },
                });
            }
            throw Object.assign(new Error(ready?.error || "页面岗位容器未就绪。"), { code: ready?.code || "job_not_ready", diagnostics: ready?.diagnostics, stack: ready?.stack });
        }
        console.log("[JobPipeline extract]", request.requestId, "readJob start", tab?.id ?? null);
        const response = await browser.tabs.sendMessage(tab.id, { type: "jobPipeline.readJob" });
        console.log("[JobPipeline extract]", request.requestId, "readJob end", tab?.id ?? null, response?.ok ?? null);
        const extractionStatus = response?.data?.metadata?.status || response?.data?.status;
        const extractionErrors = response?.data?.metadata?.errors || (response?.data?.status === "security_verification_required" ? ["security_verification_required"] : response?.data?.status === "loginRequired" ? ["login_required"] : []);
        if (extractionStatus === "blocked" && extractionErrors.includes("security_verification_required")) {
            securityVerificationDetected = true;
            const finalTab = await browser.tabs.get(tab.id).catch(() => null);
            throw Object.assign(new Error("BOSS 页面要求安全验证。请在 Safari 中完成验证后重新提交岗位链接。"), { code: "security_verification_required", diagnostics: verificationDiagnostics(finalTab) || { pageType: "security_verification" } });
        }
        if (extractionStatus === "blocked") {
            const code = extractionErrors.includes("login_required") ? "login_required" : "access_blocked";
            throw Object.assign(new Error(code === "login_required" ? "BOSS 页面要求登录后才能读取岗位信息。" : "BOSS 页面限制了岗位信息读取。"), { code, diagnostics: response?.data?.metadata || null });
        }
        if (extractionStatus === "error") {
            throw Object.assign(new Error("页面未返回可用的岗位数据。"), { code: "extraction_failed", diagnostics: response?.data?.metadata || null });
        }
        if (!response?.ok || !response.data) throw Object.assign(new Error(response?.error || "页面提取器未返回数据。"), { diagnostics: response?.diagnostics, stack: response?.stack });
        console.log("[JobPipeline extract]", request.requestId, "returnResult start", "success");
        await returnResult({ requestId: request.requestId, ok: true, job: response.data });
        console.log("[JobPipeline extract]", request.requestId, "returnResult end", "success");
    } catch (error) {
        failed = true;
        console.error("[JobPipeline extract]", request.requestId, "catch", error, error?.stack || "");
        if (error.code === "security_verification_required") securityVerificationDetected = true;
        const diagnostics = securityVerificationDetected
            ? error.diagnostics || verificationDiagnostics(await browser.tabs.get(tab?.id).catch(() => null)) || { pageType: "security_verification" }
            : error.diagnostics || await browser.tabs.sendMessage(tab?.id, { type: "jobPipeline.diagnostics" }).then((response) => response?.data).catch(() => null);
        console.log("[JobPipeline extract]", request.requestId, "returnResult start", "failure");
        await returnResult({ ...errorResult(request.requestId, error.code || "extraction_failed", error.message || String(error)), diagnostics, stack: securityVerificationDetected ? null : error.stack || null });
        console.log("[JobPipeline extract]", request.requestId, "returnResult end", "failure");
    } finally {
        activeRequestIds.delete(request.requestId);
        const shouldRemoveTab = Boolean(tab?.id && !securityVerificationDetected && (!request.debug || !failed));
        console.log("[JobPipeline extract]", request.requestId, "finally", { tabId: tab?.id ?? null, failed, debug: Boolean(request.debug), securityVerificationDetected, shouldRemoveTab });
        if (shouldRemoveTab) {
            try {
                await browser.tabs.remove(tab.id);
                console.log("[JobPipeline extract]", request.requestId, "tabs.remove end", tab.id);
            } catch (error) {
                console.error("[JobPipeline extract]", request.requestId, "tabs.remove failed", error, error?.stack || "");
            }
        }
    }
}
const LOCATOR_URL = "http://127.0.0.1:3333/internal/safari-tab-locator";
const locatorRequests = new Set();

function bossJobTabID(value) {
    try {
        const url = new URL(value);
        if (url.protocol !== "https:" || url.username || url.password || url.port ||
            !(ALLOWED_HOSTS.has(url.hostname) || url.hostname.endsWith(".zhipin.com"))) return null;
        return url.pathname.match(/^\/(?:job_detail|mpa\/html\/weijd\/weijd-job)\/([A-Za-z0-9_-]+)(?:\.html)?$/)?.[1] ?? null;
    } catch {
        return null;
    }
}

async function locateBossJobTab(request) {
    const { requestId, callbackToken, deadlineMs, url } = request ?? {};
    if (typeof requestId !== "string" || typeof callbackToken !== "string" ||
        !Number.isSafeInteger(deadlineMs) || Date.now() >= deadlineMs || locatorRequests.has(requestId)) return;
    locatorRequests.add(requestId);
    setTimeout(() => locatorRequests.delete(requestId), deadlineMs - Date.now());

    const current = () => Date.now() < deadlineMs;
    const post = (action, payload = {}) => fetch(`${LOCATOR_URL}/${action}`, {
        method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ requestId, callbackToken, ...payload }),
    });
    const report = (status, fields = {}) => post("result", { result: { status, ...fields } }).catch(() => {});
    const denied = (error) => /permission|unauthori[sz]ed|access denied|not allowed/i.test(error?.message ?? "");
    const jobID = bossJobTabID(url);
    if (!jobID) return report("invalid_source_url");
    if (!browser.tabs?.query || !browser.tabs?.get || !browser.tabs?.update) return report("permission_denied");

    let candidates;
    try {
        candidates = (await browser.tabs.query({})).filter(tab => bossJobTabID(tab.url) === jobID);
    } catch (error) {
        return report(denied(error) ? "permission_denied" : "activation_failed");
    }
    if (!current()) return;
    if (!candidates.length) return report("not_found");
    if (candidates.length > 1) return report("multiple_matches", { match_count: candidates.length });
    const tabID = candidates[0].id;
    if (!Number.isInteger(tabID)) return report("tab_unavailable");

    // The server consumes this permit once, even if the extension restarts.
    try {
        const permit = await post("activate");
        if (permit.status !== 204 || !current()) return;
    } catch {
        return;
    }

    let tab;
    try {
        tab = await browser.tabs.get(tabID);
    } catch (error) {
        return report(denied(error) ? "permission_denied" : "tab_unavailable");
    }
    if (!tab.url) return report("permission_denied");
    if (bossJobTabID(tab.url) !== jobID) return report("tab_changed");
    if (!current()) return;

    let activated;
    try {
        await browser.tabs.update(tabID, { active: true });
        activated = await browser.tabs.get(tabID);
    } catch (error) {
        return report(denied(error) ? "permission_denied" : "tab_unavailable");
    }
    if (!activated.url) return report("permission_denied");
    if (bossJobTabID(activated.url) !== jobID) return report("tab_changed");
    if (!activated.active) return report("activation_failed");

    let focused = false;
    try {
        if (current() && browser.windows?.update && Number.isInteger(activated.windowId)) {
            const window = await browser.windows.update(activated.windowId, { focused: true });
            focused = window?.id === activated.windowId && window.focused === true;
        }
    } catch {
        // The tab is selected even if Safari declines to focus its window.
    }
    return report(focused ? "matched" : "partial_success", { tab_activated: true, window_focused: focused });
}

function connectNativePort() {
    nativeReconnectScheduled = false;
    try {
        port = browser.runtime.connectNative(NATIVE_APP_ID);
        console.log("[JobPipeline native] port connected");
        port.onMessage.addListener((message) => {
            if (message?.name === "extractBossJob") extract(message.userInfo);
            else if (message?.name === "jobPipelineProbe") probe(message.userInfo);
            else if (message?.name === "locateBossJobTab") locateBossJobTab(message.userInfo);
        });
        port.onDisconnect.addListener(() => {
            console.warn("[JobPipeline native] port disconnected", browser.runtime.lastError?.message || "");
            port = null;
            if (!nativeReconnectScheduled) {
                nativeReconnectScheduled = true;
                setTimeout(connectNativePort, 1_000);
            }
        });
    } catch (error) {
        console.error("[JobPipeline native] port connection failed", error, error?.stack || "");
        if (!nativeReconnectScheduled) {
            nativeReconnectScheduled = true;
            setTimeout(connectNativePort, 1_000);
        }
    }
}
connectNativePort();
