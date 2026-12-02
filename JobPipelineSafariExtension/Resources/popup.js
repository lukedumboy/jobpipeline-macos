import "./desktop-job-parser.js";
import "./popup-messaging.js";

const statusBadge = document.querySelector("#status-badge");
const statusMessage = document.querySelector("#status-message");
const refreshButton = document.querySelector("#refresh");
const problemElement = document.querySelector("#problem");
const problemTitle = document.querySelector("#problem-title");
const problemDetail = document.querySelector("#problem-detail");
const captureContent = document.querySelector("#capture-content");
const jobTitle = document.querySelector("#job-title");
const jobSalary = document.querySelector("#job-salary");
const companyName = document.querySelector("#company-name");
const requirementChips = document.querySelector("#requirement-chips");
const detailsSection = document.querySelector("#details-section");
const detailsList = document.querySelector("#details-list");
const descriptionSection = document.querySelector("#description-section");
const descriptionElement = document.querySelector("#job-description");
const descriptionToggle = document.querySelector("#description-toggle");
const copyButton = document.querySelector("#copy");
const copyJSONButton = document.querySelector("#copy-json");
const inspectButton = document.querySelector("#inspect");
const copyReportButton = document.querySelector("#copy-report");
const copyInspectionJSONButton = document.querySelector("#copy-inspection-json");
const exportReportButton = document.querySelector("#export-report");
const copyJobHTMLButton = document.querySelector("#copy-job-html");
const exportJobHTMLButton = document.querySelector("#export-job-html");
const testPageConnectionButton = document.querySelector("#test-page-connection");
const copyDiagnosticsButton = document.querySelector("#copy-diagnostics");
const testDirectDOMButton = document.querySelector("#test-direct-dom");
const exportDirectDOMButton = document.querySelector("#export-direct-dom");
const testFileDownloadButton = document.querySelector("#test-file-download");
const exportRawDOMButton = document.querySelector("#export-raw-dom");
const copyRawDOMButton = document.querySelector("#copy-raw-dom");
const inspectionOutput = document.querySelector("#inspection-output");

const STATUS_LABELS = { loading: "读取中", success: "成功", partial: "部分成功", blocked: "受限", error: "失败" };
let currentData = null;
let currentRawData = null;
let inspection = null;
let inspectionMarkdown = "";
let descriptionExpanded = false;
let directDOMProbe = null;
const pendingDownloadURLs = new Set();
const popupDiagnostics = [];
const MAX_POPUP_DIAGNOSTICS = 100;

function diagnosticValue(value) {
    if (value === undefined) return undefined;
    if (value === null || typeof value === "boolean" || typeof value === "number") return value;
    if (Array.isArray(value)) return value.slice(0, 20).map(diagnosticValue);
    if (typeof value === "object") {
        return Object.fromEntries(Object.entries(value).slice(0, 20).map(([key, item]) => [key, diagnosticValue(item)]));
    }
    return String(value).replace(/https?:\/\/[^\s]+/gi, "[url]").slice(0, 320);
}
function recordDiagnostic(event, details = {}) {
    popupDiagnostics.push({ at: new Date().toISOString(), event, ...diagnosticValue(details) });
    if (popupDiagnostics.length > MAX_POPUP_DIAGNOSTICS) popupDiagnostics.splice(0, popupDiagnostics.length - MAX_POPUP_DIAGNOSTICS);
}
function newRequestId() {
    return `popup_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 8)}`;
}
function diagnosticLogText() {
    if (!popupDiagnostics.length) return "JobPipeline Popup diagnostics\n（尚无本次 Popup 会话的通信记录。）";
    return ["JobPipeline Popup diagnostics", "仅包含本地消息链路摘要；不会包含岗位正文、完整 URL、Cookie、Token 或 HTML。", "", ...popupDiagnostics.map((entry) => JSON.stringify(entry))].join("\n");
}

function setStatus(status, message) {
    statusBadge.dataset.status = status;
    statusBadge.textContent = STATUS_LABELS[status] || "状态未知";
    statusMessage.textContent = message;
}
function display(value) { return value || "未提供"; }
function normalizeExtraction(data) {
    if (data?.metadata && data?.job && data?.company && data?.recruiter && data?.workplace) return data;
    const status = data?.status === "loginRequired" ? "blocked" : data?.status === "success" || data?.status === "partial" ? data.status : "error";
    const errors = data?.status === "loginRequired" ? ["login_required"] : data?.status === "security_verification_required" ? ["security_verification_required"] : status === "error" ? ["legacy_extraction_error"] : [];
    return {
        job: { title: data?.position || null, salary_text: data?.salary || null, location_text: data?.city || null, experience_text: data?.experience || null, education_text: data?.education || null, description: data?.description || null, page_tags: null },
        company: { name: data?.companyFullName || null, short_name: data?.companyShort || null, size_text: data?.companySize || null, industry_text: data?.industry || null, financing_text: data?.financing || null },
        recruiter: { name: data?.recruiterName || null, title: data?.recruiterTitle || null, company_text: data?.recruiterCompany || null },
        workplace: { address_text: data?.address || null },
        metadata: { source_url: data?.url || "", extracted_at: null, status, schema_version: "legacy", missing_fields: [], errors },
    };
}
function formatForChatGPT(data) {
    const { job, company, recruiter, workplace, metadata } = data;
    return [
        "BOSS 直聘岗位资料",
        `来源 URL: ${metadata.source_url}`,
        `采集状态: ${metadata.status === "success" ? "核心资料完整" : "核心资料部分缺失"}`,
        `职位: ${display(job.title)}`,
        `公司简称: ${display(company.short_name)}`,
        `公司全称: ${display(company.name)}`,
        `薪资: ${display(job.salary_text)}`,
        `地点: ${display(job.location_text)}`,
        `经验: ${display(job.experience_text)}`,
        `学历: ${display(job.education_text)}`,
        `详细地址: ${display(workplace.address_text)}`,
        `招聘者: ${display(recruiter.name)}${recruiter.title ? `（${recruiter.title}）` : ""}${recruiter.company_text ? ` · ${recruiter.company_text}` : ""}`,
        `融资: ${display(company.financing_text)}`,
        `公司规模: ${display(company.size_text)}`,
        `行业: ${display(company.industry_text)}`,
        "",
        "职位描述（原文）:",
        display(job.description),
    ].join("\n");
}
function clearCapture() {
    currentData = null;
    currentRawData = null;
    captureContent.hidden = true;
    problemElement.hidden = true;
    detailsList.replaceChildren();
    requirementChips.replaceChildren();
    descriptionSection.hidden = true;
    descriptionElement.textContent = "";
    descriptionExpanded = false;
    copyButton.disabled = true;
    copyJSONButton.disabled = true;
}
function addChip(value) {
    if (!value) return;
    const chip = document.createElement("span");
    chip.className = "chip";
    chip.textContent = value;
    requirementChips.append(chip);
}
function addDetail(label, value) {
    if (!value) return;
    const row = document.createElement("div");
    row.className = "detail-row";
    const term = document.createElement("dt");
    const description = document.createElement("dd");
    term.textContent = label;
    description.textContent = value;
    row.append(term, description);
    detailsList.append(row);
}
function showProblem(title, detail) {
    captureContent.hidden = true;
    problemTitle.textContent = title;
    problemDetail.textContent = detail;
    problemElement.hidden = false;
}
function setDescriptionExpanded(expanded) {
    descriptionExpanded = expanded;
    descriptionElement.classList.toggle("is-collapsed", !expanded);
    descriptionToggle.textContent = expanded ? "收起" : "展开";
}
function showCapture(data, rawData) {
    const { job, company, recruiter, workplace, metadata } = data;
    currentData = data;
    currentRawData = rawData;
    captureContent.hidden = false;
    problemElement.hidden = true;
    jobTitle.textContent = job.title || "未识别职位";
    jobSalary.textContent = job.salary_text || "";
    companyName.textContent = company.name || company.short_name || "";
    requirementChips.replaceChildren();
    addChip(job.location_text);
    addChip(job.experience_text);
    addChip(job.education_text);
    detailsList.replaceChildren();
    addDetail("工作地址", workplace.address_text);
    addDetail("招聘人", [recruiter.name, recruiter.title].filter(Boolean).join(" · "));
    addDetail("所属公司", recruiter.company_text);
    addDetail("公司规模", company.size_text);
    addDetail("公司行业", company.industry_text);
    addDetail("融资信息", company.financing_text);
    detailsSection.hidden = detailsList.childElementCount === 0;
    descriptionElement.textContent = job.description || "";
    descriptionSection.hidden = !job.description;
    setDescriptionExpanded(false);
    copyButton.disabled = false;
    copyJSONButton.disabled = !rawData;
    setStatus(metadata.status, metadata.status === "success" ? "岗位资料已读取。" : "已读取可用字段；部分字段未提供。");
}
async function requestPageData(type) {
    const requestId = newRequestId();
    recordDiagnostic("request_created", { requestId, type });
    try {
        const data = await globalThis.JobPipelinePopupMessaging.requestPageData({ browserAPI: browser, type, requestId, record: recordDiagnostic });
        recordDiagnostic("request_succeeded", { requestId, type });
        return data;
    } catch (error) {
        recordDiagnostic("request_failed", { requestId, type, code: error?.code || "unknown", error: error?.message || String(error), details: error?.details || null });
        throw error;
    }
}
async function readDesktopJobFromCurrentPage() {
    if (!globalThis.JobPipelineDesktopParser?.parseDesktopJob) throw new Error("桌面岗位解析器未加载。");
    const snapshot = await readDirectDOM(true);
    if (!snapshot.hasJobDetailBody) return null;
    const visibleLength = typeof snapshot.visibleDescription === "string" ? snapshot.visibleDescription.length : 0;
    const sourceLength = typeof snapshot.descriptionTextContent === "string" ? snapshot.descriptionTextContent.length : 0;
    recordDiagnostic("desktop_parse_started", {
        domCharacterLength: snapshot.domCharacterLength,
        hasVisibleDescription: visibleLength > 0,
        visibleDescriptionLength: visibleLength,
        sourceDescriptionLength: sourceLength,
        descriptionTextDiffers: visibleLength > 0 && sourceLength > 0 && snapshot.visibleDescription !== snapshot.descriptionTextContent,
    });
    const result = globalThis.JobPipelineDesktopParser.parseDesktopJob(snapshot.html, {
        baseURL: snapshot.baseURL,
        visibleDescription: snapshot.visibleDescription,
    });
    recordDiagnostic("desktop_parse_finished", {
        status: result.metadata.status,
        errors: result.metadata.errors,
        missingFieldCount: result.metadata.missing_fields.length,
    });
    return result;
}
async function readCurrentPage() {
    clearCapture();
    setStatus("loading", "正在读取当前 BOSS 页面…");
    refreshButton.disabled = true;
    try {
        let rawData = await requestPageData("jobPipeline.readJob");
        let data = normalizeExtraction(rawData);
        if (data.metadata.status === "error" && data.metadata.errors.includes("job_container_not_found")) {
            const desktopResult = await readDesktopJobFromCurrentPage();
            if (desktopResult) {
                rawData = desktopResult;
                data = desktopResult;
            }
        }
        const status = data.metadata.status;
        if (status === "blocked") {
            const loginRequired = data.metadata.errors.includes("login_required");
            showProblem(loginRequired ? "需要登录" : "页面访问受限", loginRequired ? "请先在 Safari 中登录 BOSS 直聘后重新读取。" : "页面可能要求完成安全验证后才能读取岗位信息。");
            setStatus("blocked", loginRequired ? "页面需要登录。" : "页面访问受限。");
            return;
        }
        if (status === "error") {
            showProblem("未发现可用岗位数据", data.metadata.errors.join(" · ") || "页面结构可能尚未加载完成。");
            setStatus("error", "未发现可用岗位数据。");
            return;
        }
        showCapture(data, rawData);
    } catch (error) {
        showProblem("读取失败", error.message || String(error));
        setStatus("error", "无法读取当前页面。");
    } finally {
        refreshButton.disabled = false;
    }
}
function markdownReport(data) {
    const regions = data.pageStructure.anchoredContainers.map((group) => {
        const nodes = group.nodes.map((node) => {
            const children = node.directChildren.map((child) => `\`${child.tag}\`(${child.textLength})`).join("、") || "无";
            return `  - 节点：\`${node.selector}\`；后代节点 ${node.descendantNodeCount}；可见文本 ${node.textLength}；原始文本 ${node.rawTextLength}；裁剪：${node.visibility.visuallyClipped}\n    - 样本：${node.textSample || "（空）"}\n    - 直接子节点：${children}`;
        });
        return [`### ${group.field}`, `- 锚定 Selector：\`${group.selector}\``, `- 命中数：${group.count}`, ...nodes].join("\n");
    }).join("\n\n") || "未命中已确认的容器锚点。";
    const structures = data.structuredData.jsonLD.concat(data.structuredData.embeddedJSON).map((item) => `- ${item.format} #${item.index}：${item.parseError ? "无法解析" : JSON.stringify(item)}`).join("\n") || "未发现可解析的 JSON-LD 或 application/json。";
    const meta = data.meta.length ? data.meta.map((item) => `- \`${item.key}\`：${item.content}`) : ["未发现可导出的 meta。"];
    const configuredAnchors = data.pageStructure.anchoredContainers.length;
    const matchedAnchors = data.pageStructure.anchoredContainers.reduce((count, group) => count + group.nodes.length, 0);
    const desktop = data.desktopInspection;
    const desktopSummary = desktop
        ? [
            "## 电脑端候选 DOM 证据",
            "",
            `- 桌面岗位路由：${desktop.context.desktopJobsRoute ? "是" : "否"}`,
            `- 详情面板候选：${desktop.containers.detailPanels.length}`,
            `- 职位列表候选：${desktop.containers.jobLists.length}`,
            `- 标题候选：${desktop.fields.title.length}`,
            `- 薪资候选：${desktop.fields.salary.length}`,
            `- JD 文本锚点：${desktop.fields.jobDescription.length}`,
            `- 公司文本锚点：${desktop.fields.company.length}`,
            `- 招聘者文本锚点：${desktop.fields.recruiter.length}`,
            `- 地址文本锚点：${desktop.fields.workplace.length}`,
            `- 受限语义区域：${desktop.semanticRegions.length}`,
            "- 详情请使用“导出检查 JSON”或“复制检查 JSON”查看；候选不代表已确认字段。",
            "",
        ]
        : [];
    return ["# DOM-STRUCTURE-REPORT", "", `- 生成时间：${data.generatedAt}`, `- 页面标题：${data.page.title}`, `- 页面 URL：${data.page.url}`, `- DOM readyState：${data.page.readyState}`, `- 可见正文长度：${data.bodyTextLength}${data.bodyTextTruncated ? "（导出文本已截断）" : ""}`, `- 已配置移动端锚点：${configuredAnchors}；实际命中节点：${matchedAnchors}`, "", "## 已验证容器的层级与内容", "", regions, "", ...desktopSummary, "## 页面实际包含的文本样本", "", data.bodyText || "（没有可见正文）", "", "## Meta 信息", "", ...meta, "", "## 结构化数据摘要", "", structures, "", "## 说明", "", ...data.notes.map((note) => `- ${note}`)].join("\n");
}
function clearInspection() {
    inspection = null;
    inspectionMarkdown = "";
    inspectionOutput.value = "";
    inspectionOutput.hidden = true;
    copyReportButton.disabled = true;
    copyInspectionJSONButton.disabled = true;
    exportReportButton.disabled = true;
}
async function inspectCurrentPage() {
    clearInspection();
    setStatus("loading", "正在探查当前页面 DOM…");
    inspectButton.disabled = true;
    try {
        inspection = await requestPageData("jobPipeline.inspectPage");
        inspectionMarkdown = markdownReport(inspection);
        inspectionOutput.hidden = false;
        inspectionOutput.value = inspectionMarkdown;
        copyReportButton.disabled = false;
        copyInspectionJSONButton.disabled = false;
        exportReportButton.disabled = false;
        const configuredAnchors = inspection.pageStructure.anchoredContainers.length;
        const matchedAnchors = inspection.pageStructure.anchoredContainers.reduce((count, group) => count + group.nodes.length, 0);
        setStatus("success", `探查完成：${configuredAnchors} 个移动端锚点配置中实际命中 ${matchedAnchors} 个节点。`);
    } catch (error) {
        setStatus("error", `探查失败：${error.message || String(error)}`);
    } finally {
        inspectButton.disabled = false;
    }
}
async function copyText(text, successMessage) {
    if (!text) return;
    try {
        await navigator.clipboard.writeText(text);
        setStatus(currentData?.metadata?.status || "success", successMessage);
    } catch (_) {
        if (inspectionOutput) {
            inspectionOutput.hidden = false;
            inspectionOutput.value = text;
            inspectionOutput.focus();
            inspectionOutput.select();
        }
        setStatus("error", document.execCommand("copy") ? successMessage : "复制失败：请手动选择文本后复制。");
    }
}
function exportInspection() {
    if (!inspection) return;
    const url = URL.createObjectURL(new Blob([JSON.stringify(inspection, null, 2)], { type: "application/json" }));
    pendingDownloadURLs.add(url);
    const link = document.createElement("a");
    link.href = url;
    link.download = "jobpipeline-data-inspection.json";
    link.style.display = "none";
    document.body.append(link);
    link.click();
    link.remove();
    // Safari Popup may disappear immediately after a click. Keep each object
    // URL alive briefly instead of revoking it during pagehide/beforeunload.
    setTimeout(() => {
        URL.revokeObjectURL(url);
        pendingDownloadURLs.delete(url);
    }, 60_000);
    setStatus("success", "已请求导出 JSON；请在 Safari 下载列表中确认。");
}
async function requestJobHTMLSnapshot() {
    const snapshot = await requestPageData("jobPipeline.inspectJobHTML");
    if (!snapshot?.html) throw new Error("岗位 HTML 诊断响应未包含静态 HTML。请复制诊断日志后检查页面端响应。");
    return snapshot;
}
async function testPageConnection() {
    setStatus("loading", "正在测试页面脚本连通性…");
    testPageConnectionButton.disabled = true;
    try {
        const data = await requestPageData("jobPipeline.debugPing");
        if (!data?.alive) throw new Error("页面脚本 Ping 未返回 alive 状态。");
        setStatus("success", `页面脚本连通：DOM 状态 ${data.readyState || "未知"}。`);
    } catch (error) {
        setStatus("error", `页面脚本连通性失败：${error.message || String(error)}`);
    } finally {
        testPageConnectionButton.disabled = false;
    }
}
async function copyDiagnostics() {
    await copyText(diagnosticLogText(), "已复制本地通信诊断日志。");
}
function testFileDownload() {
    const filename = "jobpipeline-export-test.txt";
    const content = "JobPipeline export download probe\nUTF-8 验证：中文文本。\n";
    const byteSize = new TextEncoder().encode(content).byteLength;
    const href = `data:text/plain;charset=utf-8,${encodeURIComponent(content)}`;
    const link = document.createElement("a");
    link.href = href;
    link.download = filename;
    link.style.display = "none";
    document.body.append(link);
    link.click();
    link.remove();
    recordDiagnostic("data_url_download_requested", { filename, mimeType: "text/plain;charset=utf-8", byteSize, urlLength: href.length });
    setStatus("success", `已请求下载 ${filename}（${byteSize} bytes）；请在 Safari 下载列表确认是否实际保存。`);
}
async function readDirectDOM(includeHTML) {
    const requestId = newRequestId();
    const type = includeHTML ? "jobPipeline.directDOMExport" : "jobPipeline.directDOMProbe";
    recordDiagnostic("direct_dom_requested", { requestId, type });
    try {
        const data = await globalThis.JobPipelinePopupMessaging.readCurrentPageDOM({ browserAPI: browser, requestId, includeHTML, record: recordDiagnostic });
        recordDiagnostic("direct_dom_succeeded", { requestId, type, domCharacterLength: data.domCharacterLength, hasJobDetailBody: data.hasJobDetailBody, htmlReturned: typeof data.html === "string" });
        return data;
    } catch (error) {
        recordDiagnostic("direct_dom_failed", { requestId, type, code: error?.code || "unknown", error: error?.message || String(error), details: error?.details || null });
        throw error;
    }
}
function verifyRawDOMSnapshot(data) {
    if (typeof data?.html !== "string") throw new Error("完整 RAW DOM 响应未包含 HTML。");
    const localLength = data.html.length;
    const localChecksum = globalThis.JobPipelinePopupMessaging.domChecksum(data.html);
    if (data.domCharacterLength !== localLength || data.domChecksum !== localChecksum) {
        throw new Error(`RAW DOM 完整性校验失败：页面端 ${data.domCharacterLength}/${data.domChecksum}，Popup 端 ${localLength}/${localChecksum}。`);
    }
    return { characterLength: localLength, checksum: localChecksum, hasJobDetailBody: Boolean(data.hasJobDetailBody), html: data.html };
}
function rawDOMFilename() {
    const now = new Date();
    const pad = (value) => String(value).padStart(2, "0");
    return `boss-raw-dom-${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}-${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}.html`;
}
async function captureVerifiedRawDOM() {
    const snapshot = verifyRawDOMSnapshot(await readDirectDOM(true));
    recordDiagnostic("raw_dom_verified", { characterLength: snapshot.characterLength, checksum: snapshot.checksum, hasJobDetailBody: snapshot.hasJobDetailBody });
    return snapshot;
}
async function copyRawDOM() {
    setStatus("loading", "正在读取并校验完整 RAW DOM…");
    copyRawDOMButton.disabled = true;
    try {
        const snapshot = await captureVerifiedRawDOM();
        await copyText(snapshot.html, `已复制完整 RAW DOM（${snapshot.characterLength.toLocaleString()} 字符，校验 ${snapshot.checksum}）。`);
    } catch (error) {
        setStatus("error", `RAW DOM 复制失败：${error.message || String(error)}`);
    } finally {
        copyRawDOMButton.disabled = false;
    }
}
async function exportRawDOM() {
    setStatus("loading", "正在读取并校验完整 RAW DOM…");
    exportRawDOMButton.disabled = true;
    try {
        const snapshot = await captureVerifiedRawDOM();
        const filename = rawDOMFilename();
        recordDiagnostic("raw_dom_export_unavailable", { filename, characterLength: snapshot.characterLength, checksum: snapshot.checksum });
        throw new Error(`RAW DOM 已完整读取并校验（${snapshot.characterLength.toLocaleString()} 字符，${snapshot.checksum}），但当前 Safari Web Extension 没有可验证的本地文件保存通道。此前 Blob 和 data URL 下载均未保存文件；请使用“复制完整 RAW DOM”作为本地备用方式。`);
    } catch (error) {
        setStatus("error", `RAW DOM 导出未完成：${error.message || String(error)}`);
    } finally {
        exportRawDOMButton.disabled = false;
    }
}
async function testDirectDOM() {
    setStatus("loading", "正在独立读取当前页面 DOM…");
    testDirectDOMButton.disabled = true;
    exportDirectDOMButton.disabled = true;
    try {
        directDOMProbe = await readDirectDOM(false);
        exportDirectDOMButton.disabled = false;
        setStatus("success", `独立 DOM 读取成功：${directDOMProbe.domCharacterLength.toLocaleString()} 个字符；${directDOMProbe.hasJobDetailBody ? "发现" : "未发现"} job-detail-body。`);
    } catch (error) {
        directDOMProbe = null;
        setStatus("error", `独立 DOM 读取失败：${error.message || String(error)}`);
    } finally {
        testDirectDOMButton.disabled = false;
    }
}
async function exportDirectDOM() {
    if (!directDOMProbe) return;
    setStatus("loading", "正在生成当前页面静态 HTML 快照…");
    exportDirectDOMButton.disabled = true;
    try {
        const data = await readDirectDOM(true);
        const size = new Blob([data.html]).size;
        downloadTextSnapshot(data.html, "jobpipeline-current-page-dom.html", "text/html;charset=utf-8", `已请求导出完整页面 HTML（${size.toLocaleString()} bytes）；快照可能包含账号信息，仅限本地诊断使用。`);
    } catch (error) {
        setStatus("error", `完整 DOM 导出失败：${error.message || String(error)}`);
    } finally {
        exportDirectDOMButton.disabled = false;
    }
}
function downloadTextSnapshot(text, filename, type, requestedMessage) {
    const url = URL.createObjectURL(new Blob([text], { type }));
    pendingDownloadURLs.add(url);
    const link = document.createElement("a");
    link.href = url;
    link.download = filename;
    link.style.display = "none";
    document.body.append(link);
    link.click();
    link.remove();
    setTimeout(() => {
        URL.revokeObjectURL(url);
        pendingDownloadURLs.delete(url);
    }, 60_000);
    setStatus("success", requestedMessage);
}
async function copyJobHTML() {
    setStatus("loading", "正在准备岗位 HTML 诊断快照…");
    copyJobHTMLButton.disabled = true;
    try {
        const snapshot = await requestJobHTMLSnapshot();
        await copyText(snapshot.html, "已复制静态岗位 HTML 诊断快照。");
    } catch (error) {
        setStatus("error", error.message || String(error));
    } finally {
        copyJobHTMLButton.disabled = false;
    }
}
async function exportJobHTML() {
    setStatus("loading", "正在准备岗位 HTML 诊断快照…");
    exportJobHTMLButton.disabled = true;
    try {
        const snapshot = await requestJobHTMLSnapshot();
        downloadTextSnapshot(snapshot.html, "jobpipeline-job-dom-snapshot.html", "text/html;charset=utf-8", "已请求导出静态岗位 HTML；请在 Safari 下载列表中确认。");
    } catch (error) {
        setStatus("error", error.message || String(error));
    } finally {
        exportJobHTMLButton.disabled = false;
    }
}

refreshButton.addEventListener("click", readCurrentPage);
descriptionToggle.addEventListener("click", () => setDescriptionExpanded(!descriptionExpanded));
copyButton.addEventListener("click", () => copyText(currentData ? formatForChatGPT(currentData) : "", "已复制岗位信息。"));
copyJSONButton.addEventListener("click", () => copyText(currentRawData ? JSON.stringify(currentRawData, null, 2) : "", "已复制原始 JSON。"));
inspectButton?.addEventListener("click", inspectCurrentPage);
copyReportButton?.addEventListener("click", () => copyText(inspectionMarkdown, "已复制数据探查报告。"));
copyInspectionJSONButton?.addEventListener("click", () => copyText(inspection ? JSON.stringify(inspection, null, 2) : "", "已复制检查 JSON。"));
exportReportButton?.addEventListener("click", exportInspection);
copyJobHTMLButton?.addEventListener("click", copyJobHTML);
exportJobHTMLButton?.addEventListener("click", exportJobHTML);
testPageConnectionButton?.addEventListener("click", testPageConnection);
copyDiagnosticsButton.addEventListener("click", copyDiagnostics);
testFileDownloadButton?.addEventListener("click", testFileDownload);
testDirectDOMButton?.addEventListener("click", testDirectDOM);
exportDirectDOMButton?.addEventListener("click", exportDirectDOM);
exportRawDOMButton?.addEventListener("click", exportRawDOM);
copyRawDOMButton?.addEventListener("click", copyRawDOM);
recordDiagnostic("popup_initialized", { hostname: location.hostname, pathname: location.pathname });
readCurrentPage();
