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
const exportReportButton = document.querySelector("#export-report");
const inspectionOutput = document.querySelector("#inspection-output");

const STATUS_LABELS = { loading: "读取中", success: "成功", partial: "部分成功", blocked: "受限", error: "失败" };
let currentData = null;
let currentRawData = null;
let inspection = null;
let inspectionMarkdown = "";
let descriptionExpanded = false;
const pendingDownloadURLs = new Set();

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
async function activeBossTab() {
    const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
    if (!tab?.url) throw new Error("无法取得当前页面 URL。");
    const hostname = new URL(tab.url).hostname;
    if (hostname !== "zhipin.com" && !hostname.endsWith(".zhipin.com")) throw new Error("未授权访问当前网站：请在 BOSS 直聘岗位页面使用扩展。");
    return tab;
}
async function requestPageData(type) {
    const tab = await activeBossTab();
    let response;
    try { response = await browser.tabs.sendMessage(tab.id, { type }); }
    catch (_) { throw new Error("无法联系页面脚本。请确认 Safari 已允许此扩展访问 zhipin.com，然后刷新页面重试。"); }
    if (!response || response.ok !== true || !response.data) throw new Error(response?.error || "页面脚本没有返回有效数据。");
    return response.data;
}
async function readCurrentPage() {
    clearCapture();
    setStatus("loading", "正在读取当前 BOSS 页面…");
    refreshButton.disabled = true;
    try {
        const rawData = await requestPageData("jobPipeline.readJob");
        const data = normalizeExtraction(rawData);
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
    return ["# DOM-STRUCTURE-REPORT", "", `- 生成时间：${data.generatedAt}`, `- 页面标题：${data.page.title}`, `- 页面 URL：${data.page.url}`, `- DOM readyState：${data.page.readyState}`, `- 可见正文长度：${data.bodyTextLength}${data.bodyTextTruncated ? "（导出文本已截断）" : ""}`, "", "## 已验证容器的层级与内容", "", regions, "", "## 页面实际包含的文本样本", "", data.bodyText || "（没有可见正文）", "", "## Meta 信息", "", ...meta, "", "## 结构化数据摘要", "", structures, "", "## 说明", "", ...data.notes.map((note) => `- ${note}`)].join("\n");
}
async function inspectCurrentPage() {
    setStatus("loading", "正在探查当前页面 DOM…");
    inspectButton.disabled = true;
    try {
        inspection = await requestPageData("jobPipeline.inspectPage");
        inspectionMarkdown = markdownReport(inspection);
        inspectionOutput.hidden = false;
        inspectionOutput.value = inspectionMarkdown;
        copyReportButton.disabled = false;
        exportReportButton.disabled = false;
        setStatus("success", `探查完成：检查了 ${inspection.pageStructure.anchoredContainers.length} 个已验证容器。`);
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
        inspectionOutput.hidden = false;
        inspectionOutput.value = text;
        inspectionOutput.focus();
        inspectionOutput.select();
        setStatus("error", document.execCommand("copy") ? successMessage : "复制失败：请手动选择文本后复制。");
    }
}
function releaseDownloadURLs() {
    for (const url of pendingDownloadURLs) URL.revokeObjectURL(url);
    pendingDownloadURLs.clear();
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
    setStatus("success", "已请求导出 JSON；请在 Safari 下载列表中确认。");
}

refreshButton.addEventListener("click", readCurrentPage);
descriptionToggle.addEventListener("click", () => setDescriptionExpanded(!descriptionExpanded));
copyButton.addEventListener("click", () => copyText(currentData ? formatForChatGPT(currentData) : "", "已复制岗位信息。"));
copyJSONButton.addEventListener("click", () => copyText(currentRawData ? JSON.stringify(currentRawData, null, 2) : "", "已复制原始 JSON。"));
inspectButton.addEventListener("click", inspectCurrentPage);
copyReportButton.addEventListener("click", () => copyText(inspectionMarkdown, "已复制数据探查报告。"));
exportReportButton.addEventListener("click", exportInspection);
window.addEventListener("pagehide", releaseDownloadURLs);
window.addEventListener("beforeunload", releaseDownloadURLs);
readCurrentPage();
