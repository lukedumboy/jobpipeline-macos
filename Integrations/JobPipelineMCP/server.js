const express = require("express");
const crypto = require("crypto");
const fs = require("fs");
const path = require("path");
const { McpServer } = require("@modelcontextprotocol/sdk/server/mcp.js");
const { StreamableHTTPServerTransport } = require("@modelcontextprotocol/sdk/server/streamableHttp.js");
const { z } = require("zod");

const HOST = "127.0.0.1";
const PORT = Number(process.env.JOBPIPELINE_MCP_PORT || 3333);
const pendingExtractions = [];
const extractionWaiters = new Map();
const EXTRACTION_TIMEOUT_MS = 35_000;
const applicationCreationWaiters = new Map();
const applicationUpdateWaiters = new Map();
const applicationUpdateByIdempotencyKey = new Map();
const careerInitializationWaiters = new Map();
const careerPatchWaiters = new Map();
const applicationCreationByIdempotencyKey = new Map();
const inboxConversionWaiters = new Map();
const inboxConversionByIdempotencyKey = new Map();
const inboxDeletionWaiters = new Map();
const inboxStatusWaiters = new Map();
const postingReplacementWaiters = new Map();
const eventDeletionWaiters = new Map();
const APPLICATION_CREATION_TIMEOUT_MS = 35_000;
const applicationReadWaiters = new Map();
const APPLICATION_READ_TIMEOUT_MS = 10_000;
const mirroringFrameWaiters = new Map();
const MIRRORING_FRAME_TIMEOUT_MS = 15_000;
const mirroringPageWaiters = new Map();
// The App stops its scrolling workflow cooperatively before this deadline;
// this allowance is only for PNG encoding and the authenticated callback.
const MIRRORING_PAGE_TIMEOUT_MS = 130_000;
const MAX_MIRRORING_FRAME_BYTES = 3 * 1024 * 1024;
const BRIDGE_TOKEN = process.env.JOBPIPELINE_BRIDGE_TOKEN || null;
const safariProbeWaiters = new Map();
const safariLocatorWaiters = new Map();
const SAFARI_LOCATOR_TIMEOUT_MS = 10_000;
const LOCATOR_TYPE = "locate_safari_job_tab";
const SAFARI_PROBE_TIMEOUT_MS = 10_000;

function loadBundledSchema(fileName) {
  const candidates = [
    path.join(__dirname, "..", "..", "schema", fileName),
    path.join(__dirname, "..", fileName),
    path.join(__dirname, "..", "schema", fileName),
  ];
  const schemaPath = candidates.find((candidate) => fs.existsSync(candidate));
  if (!schemaPath) throw new Error(`Missing bundled JobPipeline schema: ${fileName}`);
  return JSON.parse(fs.readFileSync(schemaPath, "utf8"));
}

const APPLICATION_SCHEMA = loadBundledSchema("application.schema.json");
const INBOX_SCHEMA = loadBundledSchema("inbox.schema.json");

const requestStartTimes = new Map();

function logMCP(tool, requestId, stage, attributes = {}) {
  const parts = [`[mcp:${tool}:${requestId || "unknown"}]`, stage];
  if (attributes.status) parts.push(`status=${attributes.status}`);
  if (typeof attributes.elapsedMs === "number") parts.push(`elapsed_ms=${attributes.elapsedMs}`);
  if (attributes.code) parts.push(`code=${attributes.code}`);
  if (attributes.detail) parts.push(`detail=${attributes.detail}`);
  console.log(parts.join(" "));
}

function startRequestTime(requestId) {
  if (requestStartTimes.size > 500) {
    const oldestKey = requestStartTimes.keys().next().value;
    requestStartTimes.delete(oldestKey);
  }
  requestStartTimes.set(requestId, Date.now());
}

function elapsedMsFor(requestId) {
  const start = requestStartTimes.get(requestId);
  if (!start) return undefined;
  return Date.now() - start;
}

function finishRequestTime(requestId) {
  requestStartTimes.delete(requestId);
}

function trace(requestId, state) { logMCP("extract_boss_job", requestId, state); }
function markState(requestId, state, detail = "") { const waiter = extractionWaiters.get(requestId); if (waiter) { waiter.lastState = state; waiter.lastDetail = detail; } logMCP("extract_boss_job", requestId, state, detail ? { detail } : {}); }
function traceSafariProbe(requestId, state, detail = "") { console.log(`[safari-probe:${requestId || "unknown"}] ${state}${detail ? ` ${detail}` : ""}`); }
function markSafariProbeState(requestId, state, detail = "") {
  const waiter = safariProbeWaiters.get(requestId);
  if (waiter) {
    waiter.lastState = state;
    waiter.lastDetail = detail;
    waiter.stages.push({ state, timestamp: new Date().toISOString(), ...(detail ? { detail } : {}) });
  }
  traceSafariProbe(requestId, state, detail);
}
function isAllowedBossURL(value) { try { const url = new URL(value); return url.protocol === "https:" && (url.hostname === "zhipin.com" || url.hostname.endsWith(".zhipin.com")); } catch (_) { return false; } }
function traceCreation(requestId, state, detail = "") { logMCP("create_application", requestId, state, detail ? { detail } : {}); }
function stableJSONStringify(value) {
  if (Array.isArray(value)) return `[${value.map(stableJSONStringify).join(",")}]`;
  if (value && typeof value === "object") return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${stableJSONStringify(value[key])}`).join(",")}}`;
  return JSON.stringify(value);
}
function creationIdempotencyKey(payload) {
  return payload.idempotency_key || crypto.createHash("sha256").update(stableJSONStringify({ posting: payload.posting, assessment: payload.assessment, tracking: payload.tracking, event: payload.event || null })).digest("hex");
}
function trimCreationCache() {
  while (applicationCreationByIdempotencyKey.size > 200) applicationCreationByIdempotencyKey.delete(applicationCreationByIdempotencyKey.keys().next().value);
}
function trimUpdateCache() {
  while (applicationUpdateByIdempotencyKey.size > 200) applicationUpdateByIdempotencyKey.delete(applicationUpdateByIdempotencyKey.keys().next().value);
}
function trimInboxConversionCache() {
  while (inboxConversionByIdempotencyKey.size > 200) inboxConversionByIdempotencyKey.delete(inboxConversionByIdempotencyKey.keys().next().value);
}
function requestApplicationCreation(payload) {
  const key = creationIdempotencyKey(payload);
  const fingerprint = crypto.createHash("sha256").update(stableJSONStringify(payload)).digest("hex");
  const existing = applicationCreationByIdempotencyKey.get(key);
  if (existing) return existing.fingerprint === fingerprint ? existing.promise : Promise.resolve({ ok: false, error: { code: "idempotency_conflict", message: "该幂等键已用于不同请求。" } });
  const requestId = crypto.randomUUID();
  startRequestTime(requestId);
  let resolvePromise;
  const promise = new Promise((resolve) => { resolvePromise = resolve; });
  applicationCreationByIdempotencyKey.set(key, { promise, fingerprint });
  trimCreationCache();
  const timer = setTimeout(() => {
    const waiter = applicationCreationWaiters.get(requestId);
    if (!waiter) return;
    applicationCreationWaiters.delete(requestId);
    const queuedIndex = pendingExtractions.findIndex((request) => request.requestId === requestId);
    if (queuedIndex >= 0) pendingExtractions.splice(queuedIndex, 1);
    const elapsedMs = elapsedMsFor(requestId);
    finishRequestTime(requestId);
    logMCP("create_application", requestId, "timeout", { status: "timeout", elapsedMs });
    resolvePromise({ ok: false, error: { code: "timeout", message: "等待 JobPipeline App 创建岗位记录超时。", last_state: waiter.lastState } });
  }, APPLICATION_CREATION_TIMEOUT_MS);
  applicationCreationWaiters.set(requestId, { resolve: resolvePromise, timer, lastState: "queued" });
  pendingExtractions.push({ requestId, type: "create_application", payload: { posting: payload.posting, assessment: payload.assessment, tracking: payload.tracking, event: payload.event || null } });
  logMCP("create_application", requestId, "queued");
  return promise;
}
function requestApplicationUpdate(payload) {
  const fingerprint = crypto.createHash("sha256").update(stableJSONStringify(payload)).digest("hex");
  const key = payload.idempotency_key || fingerprint;
  const existing = applicationUpdateByIdempotencyKey.get(key);
  if (existing) return existing.fingerprint === fingerprint ? existing.promise : Promise.resolve({ ok: false, error: { code: "idempotency_conflict", message: "该幂等键已用于不同请求。" } });
  const requestId = crypto.randomUUID();
  startRequestTime(requestId);
  let resolvePromise;
  const promise = new Promise((resolve) => { resolvePromise = resolve; }); applicationUpdateByIdempotencyKey.set(key, { promise, fingerprint }); trimUpdateCache();
  const timer = setTimeout(() => {
    const waiter = applicationUpdateWaiters.get(requestId); if (!waiter) return;
    applicationUpdateWaiters.delete(requestId); const index = pendingExtractions.findIndex((request) => request.requestId === requestId);
    if (index >= 0) pendingExtractions.splice(index, 1);
    const elapsedMs = elapsedMsFor(requestId);
    finishRequestTime(requestId);
    logMCP("update_application", requestId, "timeout", { status: "timeout", elapsedMs });
    resolvePromise({ ok: false, error: { code: "timeout", message: "等待 JobPipeline App 更新岗位记录超时。" } });
  }, APPLICATION_CREATION_TIMEOUT_MS);
  applicationUpdateWaiters.set(requestId, { resolve: resolvePromise, timer }); pendingExtractions.push({ requestId, type: "update_application", payload });
  logMCP("update_application", requestId, "queued");
  return promise;
}
function requestCareerContextInitialization(payload) {
  const requestId = crypto.randomUUID();
  startRequestTime(requestId);
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      const waiter = careerInitializationWaiters.get(requestId);
      if (!waiter) return;
      careerInitializationWaiters.delete(requestId);
      const index = pendingExtractions.findIndex((request) => request.requestId === requestId);
      if (index >= 0) pendingExtractions.splice(index, 1);
      const elapsedMs = elapsedMsFor(requestId);
      finishRequestTime(requestId);
      logMCP("initialize_career_context", requestId, "timeout", { status: "timeout", elapsedMs });
      resolve({ ok: false, error: { code: "timeout", message: "等待 JobPipeline App 初始化 Career Context 超时。" } });
    }, APPLICATION_CREATION_TIMEOUT_MS);
    careerInitializationWaiters.set(requestId, { resolve, timer });
    pendingExtractions.push({ requestId, type: "initialize_career_context", payload });
    logMCP("initialize_career_context", requestId, "queued");
  });
}
function requestCareerContextPatch(type, payload) {
  const requestId = crypto.randomUUID();
  startRequestTime(requestId);
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      if (!careerPatchWaiters.has(requestId)) return;
      careerPatchWaiters.delete(requestId);
      const index = pendingExtractions.findIndex((request) => request.requestId === requestId);
      if (index >= 0) pendingExtractions.splice(index, 1);
      finishRequestTime(requestId);
      logMCP(type, requestId, "timeout", { status: "timeout" });
      resolve({ ok: false, error: { code: "timeout", message: "等待 Career Context 更新超时；结果可能已写入，请使用相同幂等键重试。" } });
    }, APPLICATION_CREATION_TIMEOUT_MS);
    careerPatchWaiters.set(requestId, { resolve, timer, type });
    pendingExtractions.push({ requestId, type, payload });
    logMCP(type, requestId, "queued");
  });
}
function requestInboxConversion(payload) {
  const key = payload.idempotency_key || crypto.createHash("sha256").update(stableJSONStringify(payload)).digest("hex");
  const existing = inboxConversionByIdempotencyKey.get(key);
  if (existing) return existing.promise;

  const requestId = crypto.randomUUID();
  startRequestTime(requestId);
  let resolvePromise;
  const promise = new Promise((resolve) => { resolvePromise = resolve; });
  inboxConversionByIdempotencyKey.set(key, { promise });
  trimInboxConversionCache();

  const timer = setTimeout(() => {
    const waiter = inboxConversionWaiters.get(requestId);
    if (!waiter) return;
    inboxConversionWaiters.delete(requestId);
    const index = pendingExtractions.findIndex((request) => request.requestId === requestId);
    if (index >= 0) pendingExtractions.splice(index, 1);
    const elapsedMs = elapsedMsFor(requestId);
    finishRequestTime(requestId);
    logMCP("convert_inbox_to_application", requestId, "timeout", { status: "timeout", elapsedMs });
    resolvePromise({ ok: false, error: { code: "timeout", message: "等待 JobPipeline App 转换 Inbox 岗位超时。" } });
  }, APPLICATION_CREATION_TIMEOUT_MS);

  inboxConversionWaiters.set(requestId, { resolve: resolvePromise, timer });
  pendingExtractions.push({ requestId, type: "convert_inbox_to_application", payload });
  logMCP("convert_inbox_to_application", requestId, "queued");
  return promise;
}
function requestInboxDeletion(payload) {
  const requestId = crypto.randomUUID();
  startRequestTime(requestId);
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      const waiter = inboxDeletionWaiters.get(requestId);
      if (!waiter) return;
      inboxDeletionWaiters.delete(requestId);
      const index = pendingExtractions.findIndex((request) => request.requestId === requestId);
      if (index >= 0) pendingExtractions.splice(index, 1);
      const elapsedMs = elapsedMsFor(requestId);
      finishRequestTime(requestId);
      logMCP("delete_inbox_items", requestId, "timeout", { status: "timeout", elapsedMs });
      resolve({ ok: false, error: { code: "timeout", message: "等待 JobPipeline App 批量删除 Inbox 岗位超时。" } });
    }, APPLICATION_CREATION_TIMEOUT_MS);
    inboxDeletionWaiters.set(requestId, { resolve, timer });
    pendingExtractions.push({ requestId, type: "delete_inbox_items", payload });
    logMCP("delete_inbox_items", requestId, "queued");
  });
}
function requestPostingReplacement(payload) {
  const requestId = crypto.randomUUID();
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      if (!postingReplacementWaiters.delete(requestId)) return;
      const index = pendingExtractions.findIndex((request) => request.requestId === requestId);
      if (index >= 0) pendingExtractions.splice(index, 1);
      resolve({ ok: false, error: { code: "timeout", message: "Posting 替换请求超时，请使用相同参数重试。" } });
    }, APPLICATION_CREATION_TIMEOUT_MS);
    postingReplacementWaiters.set(requestId, { resolve, timer });
    pendingExtractions.push({ requestId, type: "replace_application_posting", payload });
  });
}
function requestEventDeletion(payload) {
  const requestId = crypto.randomUUID();
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      if (!eventDeletionWaiters.delete(requestId)) return;
      const index = pendingExtractions.findIndex((request) => request.requestId === requestId);
      if (index >= 0) pendingExtractions.splice(index, 1);
      resolve({ ok: false, error: { code: "timeout", message: "删除请求超时，请使用相同幂等键重试并重新读取。" } });
    }, APPLICATION_CREATION_TIMEOUT_MS);
    eventDeletionWaiters.set(requestId, { resolve, timer });
    pendingExtractions.push({ requestId, type: "delete_application_event", payload });
  });
}
function requestInboxStatusUpdate(payload) {
  const requestId = crypto.randomUUID();
  startRequestTime(requestId);
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      if (!inboxStatusWaiters.has(requestId)) return;
      inboxStatusWaiters.delete(requestId);
      const index = pendingExtractions.findIndex((request) => request.requestId === requestId);
      if (index >= 0) pendingExtractions.splice(index, 1);
      finishRequestTime(requestId);
      resolve({ ok: false, error: { code: "timeout", message: "等待 Inbox 状态更新超时；请重新读取确认结果。" } });
    }, APPLICATION_CREATION_TIMEOUT_MS);
    inboxStatusWaiters.set(requestId, { resolve, timer });
    pendingExtractions.push({ requestId, type: "update_inbox_item_status", payload });
  });
}
function updateOperations(patch) {
  const allowed = { posting: { job: ["title","salary_text","location_text","experience_text","education_text","description","page_tags"], company: ["name","short_name","size_text","industry_text","financing_text"], recruiter: ["name","title","company_text"], workplace: ["address_text"], metadata: ["source_url","extracted_at","status","schema_version","missing_fields","errors"] }, assessment: ["match_score","score_origin","eligibility","rating_policy_version","notes"], tracking: ["status","stage","priority","applied_date","next_follow_up","contact_text","source_text"] };
  const operations = [];
  for (const [section, sectionValue] of Object.entries(patch || {})) {
    if (!(section in allowed) || !sectionValue || typeof sectionValue !== "object" || Array.isArray(sectionValue)) throw new Error(`Invalid patch section: ${section}`);
    if (section === "posting") for (const [group, groupValue] of Object.entries(sectionValue)) {
      if (!(group in allowed.posting) || !groupValue || typeof groupValue !== "object" || Array.isArray(groupValue)) throw new Error(`Invalid posting group: ${group}`);
      for (const [field, value] of Object.entries(groupValue)) { if (!allowed.posting[group].includes(field)) throw new Error(`Invalid posting field: ${group}.${field}`); operations.push({ path: `posting.${group}.${field}`, value }); }
    } else for (const [field, value] of Object.entries(sectionValue)) { if (!allowed[section].includes(field)) throw new Error(`Invalid patch field: ${section}.${field}`); operations.push({ path: `${section}.${field}`, value }); }
  }
  if (!operations.length) throw new Error("patch must contain at least one supported field"); return operations;
}
const communicationPolicySchema = z.object({
  schema_version: z.literal(1),
  general: z.object({
    objective: z.string(),
    guidelines: z.array(z.string()),
    constraints: z.array(z.string()),
  }).strict(),
  scenarios: z.object({
    initial_outreach: z.object({
      style: z.string(),
      mention_personal_project_names: z.boolean(),
      guidelines: z.array(z.string()),
    }).strict(),
  }).strict(),
  channel_overrides: z.record(z.string(), z.object({
    initial_outreach: z.object({
      max_chars: z.number().int().positive(),
      default_salutation: z.string(),
    }).strict(),
  }).strict()),
}).strict();

const communicationPolicyGuidance = "Before drafting candidate capability alignment, initial outreach, or other recruiting communications, read get_career_context and follow the applicable communication_policy. It does not affect job-match scoring.";

const CAREER_DOCUMENT_WRITES = ["create_career_document", "update_career_document", "delete_career_document"];
const CAREER_DOCUMENT_TOOLS = ["list_career_documents", "get_career_document", ...CAREER_DOCUMENT_WRITES];
const CAREER_DOCUMENT_WORKFLOW = "Career Documents are independent of Candidate Profile. Use read-only tools for job matching, resume comparison and recommendations. Reading is not authorization to write. Create only when the user explicitly asks to generate or save a new resume or document. Before an explicitly authorized modification or deletion, read the specific document by ID and use its current revision. Never overwrite, clear, or delete without authorization. Never write invented experience. Preserve Markdown as provided.";

function schemaModule(module) {
  if (module === "career_document") {
    return {
      fields: { id: "UUID", title: "Nonblank string", revision: "Opaque current revision", updated_at: "ISO 8601 timestamp", markdown: "Complete original string; may be empty" },
      operations: {
        list_career_documents: { read_only: true, output: "{project_id,total,documents}", includes_markdown: false, order: "updated_at DESC, id ASC" },
        get_career_document: { read_only: true, input: ["document_id"], output: "{project_id,document}" },
        create_career_document: { input: ["expected_project_id", "title", "markdown", "idempotency_key"], output: "{project_id,document}", allows_duplicate_titles: true },
        update_career_document: { input: ["expected_project_id", "document_id", "expected_revision", "patch"], patch: "At least one of title or markdown. Omitted fields are unchanged; null is invalid; empty markdown clears the body.", output: "{project_id,document}" },
        delete_career_document: { input: ["expected_project_id", "document_id", "expected_revision"], output: "{project_id,document_id,deleted}" },
      },
      revision: "Updates and deletes require the caller's current expected_revision. Re-read on conflict; do not automatically retry.",
      create_idempotency: "Replay is limited to the running JobPipeline App process. Identical project, key and payload replay the original response; different payloads with the same project/key fail with idempotency_conflict. After App restart, or when the result is uncertain, read back before retrying.",
      markdown_source_fidelity: "Keep the complete input, including whitespace, BOM and line endings. No formatting, translation, summarization or Candidate Profile sync.",
      career_context_required: false,
      workflow: { guidance: CAREER_DOCUMENT_WORKFLOW, server_enforced: false },
    };
  }
  const definitions = APPLICATION_SCHEMA.$defs;
  const workflowRules = {
    application_schema_version: APPLICATION_SCHEMA.properties.schema_version.const,
    rules: [
      { rule: "extract_boss_job is read-only", server_enforced: true, detail: "岗位提取不会创建 Application 或 Event。" },
      { rule: "check posting identity before writing", server_enforced: false, detail: "有 Inbox 时优先使用 application_id 和 history_match；没有 Inbox 或现有证据不足且确需核查时，再用 search_applications。同公司同岗位名只是疑似重复；未确认身份时暂停创建、合并或重关联并询问用户。请选择已知候选的 ID 直接查询详情。" },
      { rule: "posting source fidelity", server_enforced: false, detail: POSTING_WORKFLOW },
      { rule: "update existing records", server_enforced: true, detail: "update_application 只能更新已存在的 application_id，不能创建新记录。" },
      { rule: "real-world events are explicit", server_enforced: true, detail: "Application 创建或更新仅在请求提供 event 时追加 Event；提取岗位本身不会被视为投递。首次设置 tracking.applied_date 时，服务端要求同一请求提供 event。" },
      { rule: "preserve application history", server_enforced: true, detail: "update_application 只会应用允许且明确提供的字段；Posting 更新不会改写 Assessment 或 Tracking。已有 tracking.applied_date 不能通过 MCP 覆盖。" },
      { rule: "revision check", server_enforced: true, detail: "提供 expected_revision 时，必须与 get_application 返回的 revision 一致，否则拒绝过期写入。" },
      { rule: "idempotent retries", server_enforced: true, detail: "create_application 与 update_application 接受 idempotency_key；重试同一请求应复用同一键。创建还会以规范化 BOSS source_url 做持久化精确查重。" },
    ],
  };
  const inboxWorkflowRules = {
    rules: [
      { rule: "inbox is a collection area", server_enforced: true, detail: "Inbox 收藏不代表已经投递，也不会创建 Application 或 Event。" },
      { rule: "inbox is excluded from application metrics", server_enforced: true, detail: "Inbox 记录不计入 Applications、Events 或 Overview 的正式投递统计。" },
      { rule: "preserve captured posting", server_enforced: false, detail: "Reuse the original Inbox Posting and JD without rewriting either." },
      { rule: "conversion is managed", server_enforced: true, detail: "SQLite 项目可通过 convert_inbox_to_application 创建 Application，或通过 replace_application_posting 更换已有 Application 的 Posting 并关联 Inbox。" },
      { rule: "real application events are explicit", server_enforced: true, detail: "只有实际投递后，才可以创建 Application 与对应真实 Event。" },
    ],
  };
  switch (module) {
    case "application": return { module, schema_version: APPLICATION_SCHEMA.properties.schema_version.const, json_schema: APPLICATION_SCHEMA };
    case "posting": return { module, application_schema_version: APPLICATION_SCHEMA.properties.schema_version.const, shared_definitions: { nullableString: definitions.nullableString }, json_schema: definitions.posting };
    case "assessment": return { module, application_schema_version: APPLICATION_SCHEMA.properties.schema_version.const, json_schema: definitions.assessment, fields: { match_score: "integer 0–100 or null", score_origin: "legacy_mapped | evaluated | null", eligibility: "eligible | needs_verification | excluded | null", rating_policy_version: "positive integer or null", notes: "string or null" }, scoring_protocol: { dimensions: { career_direction: 30, technical_experience: 25, responsibilities_growth: 20, compensation_conditions: 15, competitive_advantage: 10 }, hard_constraints: "separate from score; unknown requires needs_verification", legacy_mapped: "fixed mapping, not a new evaluation", evaluated: "new evaluation" } };
    case "tracking": return { module, application_schema_version: APPLICATION_SCHEMA.properties.schema_version.const, json_schema: definitions.tracking };
    case "event": return { module, schema_version: null, json_schema: { type: "object", additionalProperties: false, required: ["id", "application_id", "date", "type", "detail", "source"], properties: { id: { type: "string", pattern: "^evt_[0-9]+$" }, application_id: { type: "string", pattern: "^app_[0-9]+$" }, date: { type: "string", format: "date" }, type: { type: "string", minLength: 1 }, detail: { type: ["string", "null"] }, source: { type: "string" } } }, validation_note: "Event type is an open non-empty string. The App verifies that application_id refers to an existing Application." };
    case "inbox": return { module, schema_version: INBOX_SCHEMA.properties.schema_version.const, json_schema: INBOX_SCHEMA, ...inboxWorkflowRules };
    case "communication_policy": return {
      module,
      schema_version: 1,
      json_schema: z.toJSONSchema(communicationPolicySchema),
      guidance: communicationPolicyGuidance,
      read_tool: "get_career_context",
      update_tool: "update_communication_policy",
      write_rule: "Full replacement only when the user explicitly requests a persistent change to their long-term communication preferences.",
    };
    case "workflows": return { module, ...workflowRules };
    default: throw new Error(`Unsupported schema module: ${module}`);
  }
}
function traceRead(requestId, state, detail = "") { logMCP(detail || "read", requestId, state); }
function traceMirroringFrame(requestId, state, detail = "") { logMCP("capture_current_iphone_frame", requestId, state, detail ? { detail } : {}); }
function traceMirroringPage(requestId, state, detail = "") { logMCP("capture_current_iphone_page", requestId, state, detail ? { detail } : {}); }
function requestApplicationRead(type, payload) {
  const requestId = crypto.randomUUID();
  startRequestTime(requestId);
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      const waiter = applicationReadWaiters.get(requestId);
      if (!waiter) return;
      applicationReadWaiters.delete(requestId);
      const queuedIndex = pendingExtractions.findIndex((request) => request.requestId === requestId);
      if (queuedIndex >= 0) pendingExtractions.splice(queuedIndex, 1);
      const elapsedMs = elapsedMsFor(requestId);
      finishRequestTime(requestId);
      logMCP(type, requestId, "timeout", { status: "timeout", elapsedMs });
      const message = CAREER_DOCUMENT_WRITES.includes(type)
        ? "Career document write timed out. The result may be uncertain; read back before retrying."
        : "等待 JobPipeline App 读取当前项目超时。";
      resolve({ ok: false, error: { code: "timeout", message, last_state: waiter.lastState } });
    }, APPLICATION_READ_TIMEOUT_MS);
    applicationReadWaiters.set(requestId, { resolve, timer, type, lastState: "queued" });
    const deadline = CAREER_DOCUMENT_TOOLS.includes(type) ? { deadlineMs: Date.now() + APPLICATION_READ_TIMEOUT_MS } : {};
    pendingExtractions.push({ requestId, type, payload, ...deadline });
    logMCP(type, requestId, "queued");
  });
}

function featureNotEnabled(tool) {
  const requestId = crypto.randomUUID();
  const error = {
    status: "not_enabled",
    code: "FEATURE_NOT_ENABLED",
    message: `${tool} 已预注册，但 Career Context 写入将在后续阶段启用。当前调用不会排队、初始化或修改本地数据。`,
  };
  logMCP(tool, requestId, "completed", { status: "failed", elapsedMs: 0, code: error.code });
  return { isError: true, structuredContent: error, content: [{ type: "text", text: JSON.stringify(error) }] };
}
function requestMirroringFrameCapture() {
  const requestId = crypto.randomUUID();
  startRequestTime(requestId);
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      const waiter = mirroringFrameWaiters.get(requestId);
      if (!waiter) return;
      mirroringFrameWaiters.delete(requestId);
      const queuedIndex = pendingExtractions.findIndex((request) => request.requestId === requestId);
      if (queuedIndex >= 0) pendingExtractions.splice(queuedIndex, 1);
      const elapsedMs = elapsedMsFor(requestId);
      finishRequestTime(requestId);
      logMCP("capture_current_iphone_frame", requestId, "timeout", { status: "timeout", elapsedMs });
      resolve({ ok: false, error: { code: "bridge_timeout", message: "等待 JobPipeline App 截取 iPhone Mirroring 画面超时。", last_state: waiter.lastState } });
    }, MIRRORING_FRAME_TIMEOUT_MS);
    mirroringFrameWaiters.set(requestId, { resolve, timer, lastState: "queued" });
    pendingExtractions.push({ requestId, type: "capture_current_iphone_frame" });
    logMCP("capture_current_iphone_frame", requestId, "queued");
  });
}
function requestMirroringPageCapture() {
  const requestId = crypto.randomUUID();
  startRequestTime(requestId);
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      const waiter = mirroringPageWaiters.get(requestId);
      if (!waiter) return;
      mirroringPageWaiters.delete(requestId);
      const queuedIndex = pendingExtractions.findIndex((request) => request.requestId === requestId);
      if (queuedIndex >= 0) pendingExtractions.splice(queuedIndex, 1);
      const elapsedMs = elapsedMsFor(requestId);
      finishRequestTime(requestId);
      logMCP("capture_current_iphone_page", requestId, "timeout", { status: "timeout", elapsedMs });
      resolve({ ok: false, error: { code: "bridge_timeout", message: "等待 JobPipeline App 完成 iPhone Mirroring 长截图采集超时。", last_state: waiter.lastState } });
    }, MIRRORING_PAGE_TIMEOUT_MS);
    mirroringPageWaiters.set(requestId, { resolve, timer, lastState: "queued" });
    pendingExtractions.push({ requestId, type: "capture_current_iphone_page" });
    logMCP("capture_current_iphone_page", requestId, "queued");
  });
}
function requestExtraction(url, debug = false) {
  const requestId = crypto.randomUUID();
  startRequestTime(requestId);
  pendingExtractions.push({ requestId, url, debug });
  logMCP("extract_boss_job", requestId, "queued");
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      const waiter = extractionWaiters.get(requestId);
      extractionWaiters.delete(requestId);
      const elapsedMs = elapsedMsFor(requestId);
      finishRequestTime(requestId);
      logMCP("extract_boss_job", requestId, "timeout", { status: "timeout", elapsedMs });
      resolve({ ok: false, error: { code: "timeout", message: "等待本地 JobPipeline App 或 Safari 提取结果超时。", lastState: waiter?.lastState || "queued", ...(waiter?.lastDetail ? { lastDetail: waiter.lastDetail } : {}) } });
    }, EXTRACTION_TIMEOUT_MS);
    extractionWaiters.set(requestId, { resolve, timer, lastState: "queued", lastDetail: url });
  });
}
function requestSafariProbe() {
  const requestId = crypto.randomUUID();
  const stages = [{ state: "queued", timestamp: new Date().toISOString() }];
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      const waiter = safariProbeWaiters.get(requestId);
      if (!waiter) return;
      markSafariProbeState(requestId, "timeout");
      safariProbeWaiters.delete(requestId);
      const queuedIndex = pendingExtractions.findIndex((request) => request.requestId === requestId);
      if (queuedIndex >= 0) pendingExtractions.splice(queuedIndex, 1);
      resolve({ ok: false, requestId, result: "timeout", stages: waiter.stages });
    }, SAFARI_PROBE_TIMEOUT_MS);
    safariProbeWaiters.set(requestId, { resolve, timer, stages, lastState: "queued", lastDetail: "" });
    pendingExtractions.push({ requestId, type: "safari_probe" });
    traceSafariProbe(requestId, "queued");
  });
}

const locatorFailureStatuses = [
  "invalid_request", "no_open_project", "project_mismatch", "inbox_not_found",
  "inbox_revision_conflict", "invalid_source_url", "safari_unavailable",
  "extension_unavailable", "bridge_unavailable", "permission_denied", "tab_unavailable", "tab_changed",
  "activation_failed", "timeout",
];
const locatorResultSchema = z.discriminatedUnion("status", [
  z.object({ status: z.literal("matched"), tab_activated: z.literal(true), window_focused: z.literal(true) }).strict(),
  z.object({ status: z.literal("partial_success"), tab_activated: z.literal(true), window_focused: z.literal(false) }).strict(),
  z.object({ status: z.literal("multiple_matches"), match_count: z.number().int().min(2) }).strict(),
  z.object({ status: z.enum(["not_found", ...locatorFailureStatuses]) }).strict(),
]);
const locatorCorrelation = {
  requestId: z.uuid(),
  callbackToken: z.string().regex(/^[a-f0-9]{64}$/),
};

function completeSafariLocator(requestId, result) {
  const waiter = safariLocatorWaiters.get(requestId);
  if (!waiter) return;
  clearTimeout(waiter.timer);
  safariLocatorWaiters.delete(requestId);
  const queued = pendingExtractions.findIndex((request) => request.requestId === requestId);
  if (queued >= 0) pendingExtractions.splice(queued, 1);
  logMCP(LOCATOR_TYPE, requestId, result.status === "timeout" ? "timeout" : "completed", {
    status: result.status, elapsedMs: Date.now() - waiter.startedAt,
  });
  waiter.resolve({ ...result, request_id: requestId, inbox_id: waiter.inboxID });
}

function requestSafariLocator(payload) {
  const requestId = crypto.randomUUID();
  const callbackToken = crypto.randomBytes(32).toString("hex");
  const startedAt = Date.now();
  const deadlineMs = startedAt + SAFARI_LOCATOR_TIMEOUT_MS;
  return new Promise((resolve) => {
    const timer = setTimeout(() => completeSafariLocator(requestId, { status: "timeout" }), SAFARI_LOCATOR_TIMEOUT_MS);
    safariLocatorWaiters.set(requestId, { resolve, timer, startedAt, deadlineMs, callbackToken, inboxID: payload.inbox_id, state: "queued" });
    pendingExtractions.push({ requestId, type: LOCATOR_TYPE, payload, callbackToken, deadlineMs });
    logMCP(LOCATOR_TYPE, requestId, "queued");
  });
}

const POSTING_SOURCE_FIDELITY = APPLICATION_SCHEMA.$defs.posting.description;
const ASSESSMENT_NOTES_DESCRIPTION = APPLICATION_SCHEMA.$defs.assessment.properties.notes.description;
const POSTING_WORKFLOW = [
  POSTING_SOURCE_FIDELITY,
  APPLICATION_SCHEMA.$defs.posting.properties.job.properties.description.description,
  APPLICATION_SCHEMA.$defs.posting.properties.metadata.description,
  ASSESSMENT_NOTES_DESCRIPTION,
].join(" ");

const WORKFLOW_INSTRUCTIONS = `JobPipeline workflow

Choose the workflow that matches the user's intent. Use JobPipeline MCP tools for routine data operations and authorized writes. Never edit SQLite, storage.json, or historical JSONL directly or use retired scripts for these operations. Use a personal workflow only when it is available to read and applies to the current user.

Source Fidelity — ${POSTING_WORKFLOW}

Analyze — Start with Inbox summaries when triaging a list. Skip full JD reads for jobs already selected to skip. For jobs that need analysis, read get_career_context and use get_inbox_item when you need the full original JD. Evaluate the match on a 0–100 scale using that policy. Only auto-dismiss when matching_policy.auto_triage.enabled is true and the score is strictly below dismiss_below_score. Use update_inbox_item_status for an eligible unlinked Inbox item and respect any read-only request. A high score alone never creates an Application.

Apply — Start with the Inbox application_id and history_match when available. application_id identifies the persisted link. Without a link, exact indicates the same posting by BOSS Job ID and probable indicates similarity. Neither result creates a link. Reuse known candidate IDs for focused checks. Use search_applications only when there is no Inbox record or existing evidence leaves a material question. Same company and role names can represent different openings. If identity is uncertain, report the candidates and ask before creating, merging, or relinking. Confirm that the user actually sent a greeting or applied before recording it. Drafting a greeting alone does not authorize an entry. Follow an explicit user instruction or a readable personal workflow for recording actions, and record only actions that actually occurred. For a confirmed new application from an unlinked Inbox item, obtain its current revision with get_inbox_item if needed, then prefer convert_inbox_to_application to create the Application and its applied Event together. Read back with get_application and get_inbox_item to verify the Event and link.

Review / Update — Use get_application for a known record and search_applications when its ID is unknown. Apply only the requested changes. Replace a Posting only when necessary, after verifying the posting identity and current links and obtaining explicit user authorization. Reuse existing records and avoid duplicate Applications or Events.

Career Documents — ${CAREER_DOCUMENT_WORKFLOW}

For writes, use the active Project ID and current revisions where the tools accept them. Reuse an idempotency key only to retry the same request and respect repository validation. Use null or omit unknown facts as the schema permits and ask when a required fact is missing. Never invent values or overwrite data without authorization. Report validation errors without bypassing checks or silently altering the input. Re-read after a conflict before proposing another write.`;

function createServer() {
  const server = new McpServer({ name: "jobpipeline-mcp", version: "0.2.0" }, { instructions: WORKFLOW_INSTRUCTIONS });
  server.registerTool("capture_current_iphone_frame", {
    description: "Captures one current frame from the iPhone Mirroring window through the already-authorized JobPipeline macOS App. It never accepts a window ID or local path, does not scroll or change the iPhone page, and returns a PNG image.",
    inputSchema: {},
  }, async () => {
    const result = await requestMirroringFrameCapture();
    if (!result.ok) {
      return {
        isError: true,
        structuredContent: result.error,
        content: [{ type: "text", text: JSON.stringify(result.error) }],
      };
    }
    const metadata = result.metadata;
    return {
      structuredContent: metadata,
      content: [
        { type: "text", text: JSON.stringify(metadata) },
        { type: "image", mimeType: "image/png", data: result.imageBase64 },
      ],
    };
  });
  server.registerTool("capture_current_iphone_page", {
    description: "Captures the current iPhone Mirroring page from its current scroll position. JobPipeline uses its existing verified scrolling and stitching workflow, returns a PNG long image plus quality metadata, and never accepts a window ID or local path. This scrolls the mirrored page but does not click, send messages, or create JobPipeline records.",
    inputSchema: {},
  }, async () => {
    const result = await requestMirroringPageCapture();
    if (!result.ok) {
      return {
        isError: true,
        structuredContent: result.error,
        content: [{ type: "text", text: JSON.stringify(result.error) }],
      };
    }
    return {
      structuredContent: result.metadata,
      content: [
        { type: "text", text: JSON.stringify(result.metadata) },
        { type: "image", mimeType: "image/png", data: result.imageBase64 },
      ],
    };
  });
  server.registerTool("start_iphone_page_capture", {
    description: "Starts a configurable iPhone Mirroring page-capture task. Future versions may scroll, optionally return to the page top, expand explicit collapsed job-detail sections, and generate local OCR. Until task-based capture is enabled, this tool returns a not-implemented error without capturing or changing the iPhone page.",
    inputSchema: z.object({
      return_to_top: z.boolean().default(false).describe("Whether a future capture task should attempt to return the current page to its top before capture"),
      expand_collapsed_sections: z.boolean().default(false).describe("Whether a future capture task should attempt to expand explicit collapsed job-detail sections"),
      include_ocr: z.boolean().default(false).describe("Whether a future capture task should generate local OCR after capture"),
    }).strict(),
  }, async () => {
    const requestId = crypto.randomUUID();
    logMCP("start_iphone_page_capture", requestId, "completed", { status: "failed", elapsedMs: 0, code: "capture_task_not_available" });
    const error = {
      status: "not_implemented",
      code: "capture_task_not_available",
      message: "异步页面采集暂未启用，请使用 capture_current_iphone_page。",
    };
    return { isError: true, structuredContent: error, content: [{ type: "text", text: JSON.stringify(error) }] };
  });
  server.registerTool("get_iphone_capture_result", {
    description: "Gets a future iPhone page-capture task's status, long image, OCR output, or all available results. Until task-based capture is enabled, this tool returns a not-implemented error and never returns a cached screenshot.",
    inputSchema: z.object({
      capture_id: z.string().optional().describe("Capture task ID; omitted in future versions means the most recent task"),
      include: z.enum(["status", "image", "ocr", "all"]).default("status").describe("Requested future result type"),
    }).strict(),
  }, async () => {
    const requestId = crypto.randomUUID();
    logMCP("get_iphone_capture_result", requestId, "completed", { status: "failed", elapsedMs: 0, code: "capture_result_not_available" });
    const error = {
      status: "not_implemented",
      code: "capture_result_not_available",
      message: "采集任务结果查询暂未启用。",
    };
    return { isError: true, structuredContent: error, content: [{ type: "text", text: JSON.stringify(error) }] };
  });
  server.registerTool("get_jobpipeline_schema", {
    description: "Returns the authoritative JobPipeline schema or workflow contract for a module, including communication_policy and career_document. Use this before constructing application writes or replacing the Communication Policy. It is read-only.",
    inputSchema: {
      module: z.enum(["application", "posting", "assessment", "tracking", "event", "inbox", "workflows", "communication_policy", "career_document"]).optional().describe("Schema module; defaults to application"),
    },
  }, async ({ module = "application" }) => {
    const requestId = crypto.randomUUID();
    const start = Date.now();
    try {
      const result = schemaModule(module);
      logMCP("get_jobpipeline_schema", requestId, "completed", { status: "success", elapsedMs: Date.now() - start, detail: `module=${module}` });
      return { structuredContent: result, content: [{ type: "text", text: JSON.stringify(result) }] };
    } catch (error) {
      logMCP("get_jobpipeline_schema", requestId, "completed", { status: "failed", elapsedMs: Date.now() - start, code: "invalid_module" });
      throw error;
    }
  });
  server.registerTool("ping_jobpipeline", {
    description: "Checks whether the local, read-only JobPipeline MCP service is available.",
    inputSchema: {},
  }, async () => {
    const requestId = crypto.randomUUID();
    const start = Date.now();
    const metadata = await requestApplicationRead("get_project_metadata", {});
    const result = {
      service: "JobPipeline MCP", status: "ok", version: "0.2.0",
      project_id: metadata.ok ? (metadata.result.project_id ?? null) : null,
      project_status: metadata.ok ? metadata.result.project_status : (metadata.error?.code || "bridge_unavailable"),
      capabilities: ["ping_jobpipeline", "extract_boss_job", LOCATOR_TYPE, "create_application", "update_application", "replace_application_posting", "delete_application_event", "search_applications", "get_application", "list_inbox_items", "get_inbox_item", "delete_inbox_items", "update_inbox_item_status", "convert_inbox_to_application", "get_career_context", ...CAREER_DOCUMENT_TOOLS, "initialize_career_context", "update_candidate_profile", "update_matching_policy", "update_communication_policy", "append_career_event", "get_jobpipeline_schema", "capture_current_iphone_frame", "capture_current_iphone_page", "start_iphone_page_capture", "get_iphone_capture_result"],
    };
    logMCP("ping_jobpipeline", requestId, "completed", { status: "success", elapsedMs: Date.now() - start });
    return { structuredContent: result, content: [{ type: "text", text: JSON.stringify(result) }] };
  });
  server.registerTool("extract_boss_job", { description: "Reads one BOSS job detail page through the local JobPipeline Safari extension. Read-only; only https://*.zhipin.com URLs are allowed.", inputSchema: { url: z.string().url().describe("BOSS job-detail HTTPS URL"), debug: z.boolean().optional().describe("Keep a failed temporary Safari tab open for manual inspection") } }, async ({ url, debug = false }) => {
    if (!isAllowedBossURL(url)) return { isError: true, content: [{ type: "text", text: JSON.stringify({ error: { code: "invalid_url", message: "Only https://*.zhipin.com URLs are allowed." } }) }] };
    const result = await requestExtraction(url, debug);
    return result.ok ? { structuredContent: result.job, content: [{ type: "text", text: JSON.stringify(result.job) }] } : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  const nullableString = z.string().nullable();
  const careerSourceSchema = z.object({
    source: z.string().min(1),
    observed_at: nullableString.optional(),
    date_precision: z.enum(["day", "month", "year", "unknown"]).nullable().optional(),
  }).strict();
  const careerDateSchema = z.object({
    value: z.string().min(1),
    precision: z.enum(["day", "month", "year", "unknown"]),
  }).strict();
  const careerEntrySchema = z.object({
    id: z.string().min(1),
    title: nullableString.optional(),
    organization: nullableString.optional(),
    description: nullableString.optional(),
    start_date: careerDateSchema.nullable().optional(),
    end_date: careerDateSchema.nullable().optional(),
    source: careerSourceSchema,
    attributes: z.record(z.string(), z.string()).nullable().optional(),
  }).strict();
  const careerCriterionSchema = z.object({
    id: z.string().min(1),
    title: z.string().min(1),
    description: nullableString.optional(),
    weight: z.number().int().nullable().optional(),
    source: careerSourceSchema,
  }).strict();
  const candidateProfileSchema = z.object({
    basics: z.object({ full_name: nullableString, location: nullableString, current_title: nullableString }).strict(),
    education: z.array(careerEntrySchema),
    work_experience: z.array(careerEntrySchema),
    projects: z.array(careerEntrySchema),
    skills: z.array(careerEntrySchema),
    languages: z.array(careerEntrySchema),
    career_summary: nullableString,
  }).strict();
  const matchingPolicySchema = z.object({
    target_locations: z.array(z.string()),
    target_roles: z.array(z.string()),
    salary_expectation: nullableString,
    hard_constraints: z.array(z.string()),
    preferences: z.array(z.string()),
    rating_criteria: z.array(careerCriterionSchema),
    auto_triage: z.object({ enabled: z.boolean(), dismiss_below_score: z.number().int().min(0).max(100) }).strict().optional(),
  }).strict();
  const careerPatchValueSchema = z.discriminatedUnion("type", [
    z.object({ type: z.literal("string"), string: z.string() }).strict(),
    z.object({ type: z.literal("strings"), strings: z.array(z.string()) }).strict(),
    z.object({ type: z.literal("entries"), entries: z.array(careerEntrySchema) }).strict(),
    z.object({ type: z.literal("criteria"), criteria: z.array(careerCriterionSchema) }).strict(),
    z.object({ type: z.literal("null") }).strict(),
  ]);
  const careerProfileOperationSchema = z.object({
    path: z.enum(["basics.full_name", "basics.location", "basics.current_title", "career_summary", "education", "work_experience", "projects", "skills", "languages"]),
    value: careerPatchValueSchema,
  }).strict();
  const careerPolicyOperationSchema = z.union([z.object({
    path: z.enum(["target_locations", "target_roles", "salary_expectation", "hard_constraints", "preferences", "rating_criteria"]),
    value: careerPatchValueSchema,
  }).strict(), z.object({
    path: z.literal("auto_triage.enabled"),
    value: z.object({ type: z.literal("boolean"), boolean: z.boolean() }).strict(),
  }).strict(), z.object({
    path: z.literal("auto_triage.dismiss_below_score"),
    value: z.object({ type: z.literal("integer"), integer: z.number().int().min(0).max(100) }).strict(),
  }).strict()]);
  const careerWriteBaseSchema = {
    expected_project_id: z.string().regex(/^project_[0-9a-f]{24}$/).describe("Required current project identifier returned by get_career_context"),
    expected_revision: z.string().min(1).describe("Required Career Context revision returned by get_career_context"),
    idempotency_key: z.string().min(1).max(128).describe("Reuse only when retrying the exact same request"),
    actor: z.enum(["user", "ai"]),
    change_reason: z.string().min(1).max(1000).describe("User-approved reason for this proposed Career Context change"),
  };
  const describePostingFields = (group, fields, partial = false) => {
    const spec = APPLICATION_SCHEMA.$defs.posting.properties[group];
    const schema = z.object(Object.fromEntries(
      Object.entries(fields).map(([field, validator]) => [field, validator.describe(spec.properties[field].description)])
    ));
    return (partial ? schema.strict().optional() : schema).describe(spec.description);
  };
  const postingSchema = z.object({
    job: describePostingFields("job", { title: nullableString, salary_text: nullableString, location_text: nullableString, experience_text: nullableString, education_text: nullableString, description: nullableString, page_tags: z.array(z.string()).nullable() }),
    company: describePostingFields("company", { name: nullableString, short_name: nullableString, size_text: nullableString, industry_text: nullableString, financing_text: nullableString }),
    recruiter: describePostingFields("recruiter", { name: nullableString, title: nullableString, company_text: nullableString }),
    workplace: describePostingFields("workplace", { address_text: nullableString }),
    metadata: describePostingFields("metadata", { source_url: nullableString, extracted_at: nullableString, status: z.enum(["success", "partial", "blocked", "error"]), schema_version: nullableString, missing_fields: z.array(z.string()), errors: z.array(z.string()) }),
  }).describe(POSTING_SOURCE_FIDELITY);
  const dateString = z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "Expected YYYY-MM-DD").nullable();
  const optionalNullableString = z.string().nullable().optional();
  const optionalDateString = z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "Expected YYYY-MM-DD").nullable().optional();
  const updatePatchSchema = z.object({
    posting: z.object({
      job: describePostingFields("job", { title: optionalNullableString, salary_text: optionalNullableString, location_text: optionalNullableString, experience_text: optionalNullableString, education_text: optionalNullableString, description: optionalNullableString, page_tags: z.array(z.string()).nullable().optional() }, true),
      company: describePostingFields("company", { name: optionalNullableString, short_name: optionalNullableString, size_text: optionalNullableString, industry_text: optionalNullableString, financing_text: optionalNullableString }, true),
      recruiter: describePostingFields("recruiter", { name: optionalNullableString, title: optionalNullableString, company_text: optionalNullableString }, true),
      workplace: describePostingFields("workplace", { address_text: optionalNullableString }, true),
      metadata: describePostingFields("metadata", { source_url: optionalNullableString, extracted_at: optionalNullableString, status: z.enum(["success", "partial", "blocked", "error"]).nullable().optional(), schema_version: optionalNullableString, missing_fields: z.array(z.string()).optional(), errors: z.array(z.string()).optional() }, true),
    }).strict().optional().describe(POSTING_SOURCE_FIDELITY),
    assessment: z.object({ match_score: z.number().int().min(0).max(100).nullable().optional(), score_origin: z.enum(["legacy_mapped", "evaluated"]).nullable().optional(), eligibility: z.enum(["eligible", "needs_verification", "excluded"]).nullable().optional(), rating_policy_version: z.number().int().positive().nullable().optional(), notes: optionalNullableString.describe(ASSESSMENT_NOTES_DESCRIPTION) }).strict().optional(),
    tracking: z.object({ status: z.enum(["applied", "active", "offer", "rejected", "paused", "withdrawn"]).optional(), stage: optionalNullableString, priority: z.enum(["high", "medium", "low", "watch"]).optional(), applied_date: optionalDateString, next_follow_up: optionalDateString, contact_text: optionalNullableString, source_text: optionalNullableString }).strict().optional(),
  }).strict().refine((patch) => Object.values(patch).some((section) => section && Object.keys(section).length > 0), "patch must contain at least one supported field");
  server.registerTool("create_application", {
    description: "Creates one Application Schema v2 record in the JobPipeline project currently open in the macOS App. This mutates local job-search data; only use when the user explicitly requested creation. For a confirmed application from an existing Inbox item, prefer convert_inbox_to_application to reuse its original Posting. For screenshots or text supplied by the user, keep source fields and the original JD, use null for unknown facts, and put analysis in assessment.notes.",
    inputSchema: {
      posting: postingSchema,
      assessment: z.object({ match_score: z.number().int().min(0).max(100).nullable(), score_origin: z.enum(["legacy_mapped", "evaluated"]).nullable(), eligibility: z.enum(["eligible", "needs_verification", "excluded"]).nullable(), rating_policy_version: z.number().int().positive().nullable(), notes: nullableString.describe(ASSESSMENT_NOTES_DESCRIPTION) }).strict(),
      tracking: z.object({ status: z.enum(["applied", "active", "offer", "rejected", "paused", "withdrawn"]), stage: nullableString, priority: z.enum(["high", "medium", "low", "watch"]), applied_date: dateString, next_follow_up: dateString, contact_text: nullableString, source_text: nullableString }),
      event: z.object({ date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "Expected YYYY-MM-DD"), type: z.string().min(1), detail: nullableString, source: z.string().min(1) }).optional(),
      idempotency_key: z.string().min(1).max(128).optional().describe("Reuse the same key only when retrying the exact same creation request"),
    },
  }, async (payload) => {
    const result = await requestApplicationCreation(payload);
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("update_application", {
    description: "Updates only explicitly provided, schema-approved fields of an existing Application Schema v2 record in the currently open JobPipeline project. Correct Posting only with explicit user authorization and supporting source evidence. Preserve the original JD and put analysis in assessment.notes. Read the get_jobpipeline_schema workflow contract first; provide expected_revision from get_application and an idempotency_key for a retry. An optional event records a real-world action only.",
    inputSchema: { application_id: z.string().regex(/^app_[0-9]+$/), patch: updatePatchSchema.describe("Nested partial patch. Only documented posting, assessment, and tracking fields are accepted."), posting_mode: z.enum(["fill_missing", "replace_provided"]).optional(), expected_revision: z.string().nullable().optional(), event: z.object({ date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/), type: z.string().min(1), detail: nullableString, source: z.string().min(1) }).optional(), idempotency_key: z.string().min(1).max(128).optional() },
  }, async (payload) => {
    let updatePayload;
    try { updatePayload = { application_id: payload.application_id, operations: updateOperations(payload.patch), posting_mode: payload.posting_mode || "fill_missing", expected_revision: payload.expected_revision, event: payload.event }; }
    catch (error) { return { isError: true, content: [{ type: "text", text: JSON.stringify({ code: "validation_error", message: error.message }) }] }; }
    const result = await requestApplicationUpdate({ ...updatePayload, idempotency_key: payload.idempotency_key });
    return result.ok ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] } : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("search_applications", {
    description: "查找当前项目的 Application 或检查疑似重复记录。公司匹配仅用于筛选候选；返回摘要，不包含完整 JD 或 Notes。",
    inputSchema: {
      query: z.string().optional().describe("Searches company OR role by case-insensitive substring"),
      company: z.string().optional().describe("Case-insensitive company-name substring"),
      company_match_mode: z.enum(["smart"]).optional().describe("Optional. Use 'smart' only with company to rank exact, prefix, contains, and bounded OCR-fuzzy company-name candidates."),
      min_match_score: z.number().int().min(0).max(100).optional(),
      max_match_score: z.number().int().min(0).max(100).optional(),
      eligibility: z.enum(["eligible", "needs_verification", "excluded"]).optional(),
      sort_by: z.enum(["match_score"]).optional(),
      sort_order: z.enum(["asc", "desc"]).optional(),
      status: z.string().optional().describe("Exact Tracking.status match"),
      priority: z.string().optional().describe("Exact Tracking.priority match"),
      stage: z.string().optional().describe("Exact Tracking.stage match"),
      applied_only: z.boolean().optional().describe("Only applications with an applied_date"),
      limit: z.number().int().min(1).max(50).optional().describe("Maximum results; defaults to 20"),
      offset: z.number().int().min(0).optional().describe("Pagination offset; defaults to 0"),
    },
  }, async (payload) => {
    const result = await requestApplicationRead("search_applications", payload);
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("get_application", {
    description: `根据 Application ID 获取完整岗位资料、评估、跟踪信息及关联事件。适用于深入分析、复盘和准备更新已有岗位。 ${communicationPolicyGuidance}`,
    inputSchema: { application_id: z.string().regex(/^app_[0-9]+$/).describe("Application Schema v2 ID") },
  }, async (payload) => {
    const result = await requestApplicationRead("get_application", payload);
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("list_inbox_items", {
    description: "列出或筛选当前 JobPipeline 项目的 Job Inbox 收藏岗位。返回摘要、真实关联 application_id 和派生 history_match。未关联时 exact 表示同一 BOSS 岗位，probable 表示相似候选。仅在需要完整资料或当前 Revision 时调用 get_inbox_item，已决定跳过的岗位无需读取 JD。",
    inputSchema: z.object({
      query: z.string().optional().describe("Case-insensitive company OR role substring match"),
      capture_source: z.enum(["safari_dom", "iphone_ocr"]).optional().describe("Exact capture source"),
      collection_status: z.enum(["collected", "reviewed", "dismissed"]).optional().describe("Exact Inbox collection status"),
      linked_to_application: z.boolean().optional().describe("Whether application_id is present"),
      limit: z.number().int().min(1).max(50).optional().describe("Maximum results; defaults to 20"),
      offset: z.number().int().min(0).optional().describe("Pagination offset; defaults to 0"),
    }).strict(),
  }, async (payload) => {
    const result = await requestApplicationRead("list_inbox_items", payload);
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool(LOCATOR_TYPE, {
    description: "Locate and activate a uniquely matching, already-open Safari job tab for an Inbox item. Use only when the user explicitly asks to locate the tab. Analysis or drafting a message never triggers it. It does not send messages or record applications or events.",
    inputSchema: z.object({
      inbox_id: z.string().regex(/^inbox_[0-9]+$/),
      expected_project_id: z.string().regex(/^project_[0-9a-f]{24}$/),
      expected_inbox_revision: z.string().min(1),
    }).strict(),
  }, async (payload) => {
    const result = BRIDGE_TOKEN
      ? await requestSafariLocator(payload)
      : { status: "bridge_unavailable", inbox_id: payload.inbox_id };
    return {
      ...(locatorFailureStatuses.includes(result.status) && { isError: true }),
      structuredContent: result, content: [{ type: "text", text: JSON.stringify(result) }],
    };
  });
  server.registerTool("get_inbox_item", {
    description: `根据 Inbox ID 获取完整原始 Posting 与 JD、实际 Application 关联和 Revision。派生的 history_match 仅供参考。 ${communicationPolicyGuidance}`,
    inputSchema: z.object({
      inbox_id: z.string().regex(/^inbox_[0-9]+$/).describe("Job Inbox Schema v1 ID"),
    }).strict(),
  }, async (payload) => {
    const result = await requestApplicationRead("get_inbox_item", payload);
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  const documentID = z.string().uuid().describe("Exact document UUID from the list or detail tool");
  const expectedProjectID = z.string().min(1).describe("Project ID returned by a career document read");
  const expectedRevision = z.string().min(1).describe("Current document revision returned by get_career_document");
  const documentTitle = z.string().min(1).describe("Document title; same titles are allowed");
  const markdown = z.string().describe("Complete original Markdown, including whitespace and line endings; empty is allowed");
  function registerCareerDocumentTool(name, description, inputSchema) {
    server.registerTool(name, { description, inputSchema: inputSchema.strict() }, async (payload) => {
      const result = await requestApplicationRead(name, payload);
      const structuredContent = result.ok ? result.result : result.error;
      return { ...(result.ok ? {} : { isError: true }), structuredContent, content: [{ type: "text", text: JSON.stringify(structuredContent) }] };
    });
  }
  registerCareerDocumentTool("list_career_documents", "Read-only. Lists Career Documents metadata, omitting Markdown. Documents are independent of Candidate Profile.", z.object({}));
  registerCareerDocumentTool("get_career_document", "Read-only. Reads one Career Document by UUID with the complete original Markdown and current revision. Reading does not authorize a write.", z.object({
    document_id: documentID,
  }));
  registerCareerDocumentTool("create_career_document", "Create only at the user's explicit request to generate or save a new document. Never overwrites a same-title document. Identical retries replay only within the running JobPipeline App process. After a timeout or App restart, read back before retrying.", z.object({
    expected_project_id: expectedProjectID,
    title: documentTitle,
    markdown,
    idempotency_key: z.string().min(1).describe("Unique per project; reuse only for an identical request"),
  }));
  registerCareerDocumentTool("update_career_document", "Modify only the specified document with explicit user authorization. Read it first and use its current revision. An empty Markdown string explicitly clears the body. Read back after a timeout or conflict.", z.object({
    expected_project_id: expectedProjectID,
    document_id: documentID,
    expected_revision: expectedRevision,
    patch: z.object({ title: documentTitle.optional(), markdown: markdown.optional() }).strict()
      .refine((patch) => patch.title !== undefined || patch.markdown !== undefined, "Provide title or markdown"),
  }));
  registerCareerDocumentTool("delete_career_document", "Delete only at the user's explicit request for the exact document UUID. Read it first and use its current revision. Read back after a timeout or conflict.", z.object({
    expected_project_id: expectedProjectID,
    document_id: documentID,
    expected_revision: expectedRevision,
  }));
  server.registerTool("get_career_context", {
    description: `Reads the initialized Career Context, including candidate_profile, matching_policy with Auto-Triage, communication_policy, and its revision. Read-only. ${communicationPolicyGuidance}`,
    inputSchema: z.object({}).strict(),
  }, async () => {
    const result = await requestApplicationRead("get_career_context", {});
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("initialize_career_context", {
    description: "Explicitly initializes Career Context once for the currently open writable SQLite project. Use only after the user has approved these exact profile and policy values. It never overwrites an existing context; retries require the same idempotency_key and identical request.",
    inputSchema: z.object({
      expected_project_id: z.string().regex(/^project_[0-9a-f]{24}$/).describe("Required current project identifier returned by JobPipeline"),
      candidate_profile: candidateProfileSchema.describe("Initial source-backed Candidate Profile; preserve stable IDs and source metadata"),
      matching_policy: matchingPolicySchema.describe("Initial Matching Policy; salary expectation or hard constraints require explicit_user_approval"),
      idempotency_key: z.string().min(1).max(128).describe("Reuse only when retrying this exact initialization request"),
      actor: z.enum(["user", "ai"]),
      change_reason: z.string().min(1).max(1000).describe("The user's explicit reason and approval context for initialization"),
      policy_authorization: z.enum(["none", "explicit_user_approval"]).describe("Must be explicit_user_approval when initial policy sets salary_expectation, hard_constraints, or non-default auto_triage"),
    }).strict(),
  }, async (payload) => {
    const result = await requestCareerContextInitialization(payload);
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("update_candidate_profile", {
    description: "Updates the current SQLite candidate profile with explicit user-approved changes. Requires project identity, revision and idempotency key; automatically records an audit event.",
    inputSchema: z.object({
      ...careerWriteBaseSchema,
      profile_operations: z.array(careerProfileOperationSchema).max(32),
      entry_deletions: z.array(z.object({
        collection: z.enum(["education", "work_experience", "projects", "skills", "languages"]),
        entry_id: z.string().min(1),
      }).strict()).max(32).optional(),
    }).strict().refine((value) => value.profile_operations.length > 0 || (value.entry_deletions?.length ?? 0) > 0, "Provide at least one profile operation or entry deletion."),
  }, async (payload) => {
    const result = await requestCareerContextPatch("update_candidate_profile", payload);
    return result.ok ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] } : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("update_matching_policy", {
    description: "Updates the current SQLite matching policy with explicit user-approved changes. Obtain the user’s approval for the specific salary, hard-constraint, Auto-Triage enablement, or threshold changes before declaring explicit_user_approval; actor=ai is not authorization.",
    inputSchema: z.object({
      ...careerWriteBaseSchema,
      policy_authorization: z.enum(["none", "explicit_user_approval"]),
      policy_operations: z.array(careerPolicyOperationSchema).min(1).max(32),
    }).strict(),
  }, async (payload) => {
    const result = await requestCareerContextPatch("update_matching_policy", payload);
    return result.ok ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] } : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("update_communication_policy", {
    description: `Replaces the full Communication Policy. Only use when the user explicitly requests a persistent change to their long-term communication preferences. A one-off drafting request does not authorize a write. Read the current revision with get_career_context and use get_jobpipeline_schema for the complete object. ${communicationPolicyGuidance}`,
    inputSchema: z.object({
      ...careerWriteBaseSchema,
      policy_authorization: z.literal("explicit_user_approval"),
      communication_policy: communicationPolicySchema,
    }).strict(),
  }, async (payload) => {
    const result = await requestCareerContextPatch("update_communication_policy", payload);
    return result.ok ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] } : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("append_career_event", {
    description: "Pre-registered but unavailable. A future release will record a revision-checked Career Context audit event with a caller-supplied reason. This Phase 2A tool always returns FEATURE_NOT_ENABLED and never writes data.",
    inputSchema: z.object({
      ...careerWriteBaseSchema,
      event: z.object({
        type: z.enum(["initialized", "patched", "entry_deleted"]),
        changed_paths: z.array(z.string().min(1)).max(64),
      }).strict(),
      policy_authorization: z.enum(["none", "explicit_user_approval"]),
    }).strict(),
  }, async () => featureNotEnabled("append_career_event"));
  server.registerTool("replace_application_posting", {
    description: "Use an existing Inbox posting for an existing Application in the current SQLite project and link that Inbox to the Application, preserving Assessment, Tracking, and Events. Use only when replacement is necessary, posting identity and existing links have been checked, and the user explicitly authorized the replacement. Supply both current revisions. A retry of a committed link returns the current revisions.",
    inputSchema: z.object({
      expected_project_id: z.string().regex(/^project_[0-9a-f]{24}$/),
      application_id: z.string().regex(/^app_[0-9]+$/),
      inbox_id: z.string().regex(/^inbox_[0-9]+$/),
      expected_application_revision: z.string().min(1),
      expected_inbox_revision: z.string().min(1),
    }).strict(),
  }, async (payload) => {
    const result = await requestPostingReplacement(payload);
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("delete_application_event", {
    description: "Delete one explicitly identified Application Event after verifying project, Application revision and Event revision. Retries with the same idempotency key and identical request are safe. Tracking is not changed.",
    inputSchema: z.object({
      expected_project_id: z.string().regex(/^project_[0-9a-f]{24}$/),
      application_id: z.string().regex(/^app_[0-9]+$/), event_id: z.string().regex(/^evt_[0-9]+$/),
      expected_revision: z.string().min(1), expected_event_revision: z.string().min(1),
      idempotency_key: z.string().min(1).max(128),
    }).strict(),
  }, async (payload) => {
    const result = await requestEventDeletion(payload);
    return result.ok ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("update_inbox_item_status", {
    description: "Atomically updates collection status of explicitly selected, unlinked Inbox items in the current SQLite project. Each revision must match; no other fields are changed.",
    inputSchema: z.object({
      expected_project_id: z.string().regex(/^project_[0-9a-f]{24}$/),
      items: z.array(z.object({ inbox_id: z.string().regex(/^inbox_[0-9]+$/), expected_revision: z.string().min(1), collection_status: z.enum(["collected", "reviewed", "dismissed"]) }).strict()).min(1).max(50),
    }).strict(),
  }, async (payload) => {
    const result = await requestInboxStatusUpdate(payload);
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("delete_inbox_items", {
    description: "Atomically deletes only the explicitly selected, unlinked Job Inbox records from the current SQLite project. Every item must include the revision returned by get_inbox_item; any invalid, stale, missing, or Application-linked item rejects the entire request.",
    inputSchema: z.object({
      expected_project_id: z.string().regex(/^project_[0-9a-f]{24}$/).describe("Required current project identifier returned by JobPipeline"),
      items: z.array(z.object({
        inbox_id: z.string().regex(/^inbox_[0-9]+$/),
        expected_revision: z.string().min(1),
      }).strict()).min(1).max(50).describe("Explicit Inbox records to delete; no implicit filtering is supported"),
    }).strict(),
  }, async (payload) => {
    const result = await requestInboxDeletion(payload);
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("convert_inbox_to_application", {
    description: "Safely converts an already-applied Job Inbox record into one Application and its applied Event. SQLite projects only: expected_project_id and expected_inbox_revision are required to prevent stale or cross-project writes. Retries return the persisted conversion result without creating duplicates. Use the percentage assessment fields and notes.",
    inputSchema: z.object({
      inbox_id: z.string().regex(/^inbox_[0-9]+$/),
      assessment: z.object({ match_score: z.number().int().min(0).max(100).nullable(), score_origin: z.enum(["legacy_mapped", "evaluated"]).nullable(), eligibility: z.enum(["eligible", "needs_verification", "excluded"]).nullable(), rating_policy_version: z.number().int().positive().nullable(), notes: nullableString }).strict(),
      tracking: z.object({
        status: z.enum(["applied", "active", "offer", "rejected", "paused", "withdrawn"]),
        stage: nullableString,
        priority: z.enum(["high", "medium", "low", "watch"]),
        applied_date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "Expected YYYY-MM-DD"),
        next_follow_up: dateString,
        contact_text: nullableString,
        source_text: nullableString,
      }).strict(),
      event: z.object({
        date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "Expected YYYY-MM-DD"),
        type: z.literal("applied").describe("An Inbox conversion is limited to a real applied event"),
        detail: nullableString,
        source: z.string().min(1),
      }).strict(),
      expected_inbox_revision: z.string().min(1).describe("Required Inbox revision returned by get_inbox_item"),
      expected_project_id: z.string().regex(/^project_[0-9a-f]{24}$/).describe("Required current project identifier returned by JobPipeline"),
      idempotency_key: z.string().min(1).max(128).optional().describe("Reuse only for retrying the same conversion request"),
    }).strict(),
  }, async (payload) => {
    const result = await requestInboxConversion(payload);
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  return server;
}

const app = express();
app.use(express.json({ limit: "6mb" }));
app.get("/health", (_req, res) => res.json({ service: "JobPipeline MCP", status: "ok", version: "0.2.0" }));
function safariExtensionCors(req, res, next) {
  const origin = req.get("Origin");
  if (origin && /^safari-web-extension:\/\/[0-9A-F-]+$/i.test(origin)) {
    res.set({ "Access-Control-Allow-Origin": origin, "Access-Control-Allow-Methods": "POST, OPTIONS", "Access-Control-Allow-Headers": "Content-Type", "Vary": "Origin" });
  }
  next();
}
function requireBridgeAuthorization(req, res, next) {
  if (!BRIDGE_TOKEN || req.get("X-JobPipeline-Bridge-Token") === BRIDGE_TOKEN) return next();
  return res.status(403).json({ error: "App bridge authorization required" });
}
app.get("/internal/next", requireBridgeAuthorization, (_req, res) => {
  let request = pendingExtractions.shift();
  while (request?.type === LOCATOR_TYPE && Date.now() >= request.deadlineMs) {
    completeSafariLocator(request.requestId, { status: "timeout" });
    request = pendingExtractions.shift();
  }
  if (request?.type === LOCATOR_TYPE) {
    const waiter = safariLocatorWaiters.get(request.requestId);
    waiter.state = "claimed";
    logMCP(LOCATOR_TYPE, request.requestId, "claimed");
  }
  else if (request?.type === "safari_probe") markSafariProbeState(request.requestId, "claimed");
  else if (request?.type === "create_application") {
    const waiter = applicationCreationWaiters.get(request.requestId);
    if (waiter) waiter.lastState = "claimed";
    logMCP("create_application", request.requestId, "claimed");
  }
  else if (request?.type === "update_application") { logMCP("update_application", request.requestId, "claimed"); }
  else if (request?.type === "initialize_career_context") { logMCP("initialize_career_context", request.requestId, "claimed"); }
  else if (request?.type === "convert_inbox_to_application") { logMCP("convert_inbox_to_application", request.requestId, "claimed"); }
  else if (request?.type === "delete_inbox_items") { logMCP("delete_inbox_items", request.requestId, "claimed"); }
  else if (request?.type === "capture_current_iphone_frame") {
    const waiter = mirroringFrameWaiters.get(request.requestId);
    if (waiter) waiter.lastState = "claimed";
    logMCP("capture_current_iphone_frame", request.requestId, "claimed");
  }
  else if (request?.type === "capture_current_iphone_page") {
    const waiter = mirroringPageWaiters.get(request.requestId);
    if (waiter) waiter.lastState = "claimed";
    logMCP("capture_current_iphone_page", request.requestId, "claimed");
  }
  else if (["search_applications", "get_application", "list_inbox_items", "get_inbox_item", "get_career_context", "get_project_metadata", ...CAREER_DOCUMENT_TOOLS].includes(request?.type)) {
    const waiter = applicationReadWaiters.get(request.requestId);
    if (waiter) waiter.lastState = "claimed";
    logMCP(request.type, request.requestId, "claimed");
  }
  else if (request) markState(request.requestId, "claimed");
  return request ? res.json(request) : res.status(204).end();
});
function activeSafariLocator(correlation, res) {
  const waiter = safariLocatorWaiters.get(correlation.requestId);
  if (!waiter) {
    res.status(404).json({ error: "Unknown or expired locator request" });
    return;
  }
  if (!crypto.timingSafeEqual(Buffer.from(waiter.callbackToken), Buffer.from(correlation.callbackToken))) {
    res.status(403).json({ error: "Locator authorization required" });
    return;
  }
  if (Date.now() >= waiter.deadlineMs) {
    completeSafariLocator(correlation.requestId, { status: "timeout" });
    res.status(410).json({ error: "Locator request expired" });
    return;
  }
  if (waiter.state === "queued") {
    res.status(409).json({ error: "Locator request is not claimed" });
    return;
  }
  return waiter;
}

app.options("/internal/safari-tab-locator/:action", safariExtensionCors, (_req, res) => res.status(204).end());
app.post("/internal/safari-tab-locator/activate", safariExtensionCors, (req, res) => {
  const parsed = z.object(locatorCorrelation).strict().safeParse(req.body);
  if (!parsed.success) return res.status(400).json({ error: "Invalid locator authorization" });
  const waiter = activeSafariLocator(parsed.data, res);
  if (!waiter) return;
  if (waiter.state !== "claimed") return res.status(409).json({ error: "Locator activation already authorized" });
  waiter.state = "activation_authorized";
  logMCP(LOCATOR_TYPE, parsed.data.requestId, waiter.state);
  return res.status(204).end();
});
app.post("/internal/safari-tab-locator/result", safariExtensionCors, (req, res) => {
  const parsed = z.object({ ...locatorCorrelation, result: locatorResultSchema }).strict().safeParse(req.body);
  if (!parsed.success) return res.status(400).json({ error: "Invalid locator result" });
  const waiter = activeSafariLocator(parsed.data, res);
  if (!waiter) return;
  if (parsed.data.result.tab_activated && waiter.state !== "activation_authorized") {
    return res.status(409).json({ error: "Locator activation was not authorized" });
  }
  completeSafariLocator(parsed.data.requestId, parsed.data.result);
  return res.status(202).json({ accepted: true });
});
app.options("/internal/state", safariExtensionCors, (_req, res) => res.status(204).end());
app.post("/internal/state", safariExtensionCors, (req, res) => {
  const { requestId, state, detail } = req.body || {};
  if (safariProbeWaiters.has(requestId)) {
    markSafariProbeState(requestId, state || "state", detail);
    if (state === "native_dispatch_failed") {
      const waiter = safariProbeWaiters.get(requestId);
      clearTimeout(waiter.timer);
      safariProbeWaiters.delete(requestId);
      waiter.resolve({ ok: false, requestId, result: "native_dispatch_failed", stages: waiter.stages });
    }
    return res.status(202).json({ accepted: true });
  }
  if (!extractionWaiters.has(requestId)) return res.status(404).json({ error: "Unknown or expired request" });
  markState(requestId, state || "state", detail);
  return res.status(202).json({ accepted: true });
});
app.options("/internal/result", safariExtensionCors, (_req, res) => res.status(204).end());
app.post("/internal/result", safariExtensionCors, (req, res) => {
  const { requestId, ok, job, error, diagnostics, stack } = req.body || {};
  const waiter = extractionWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired request" });
  clearTimeout(waiter.timer);
  extractionWaiters.delete(requestId);
  const elapsedMs = elapsedMsFor(requestId);
  finishRequestTime(requestId);
  logMCP("extract_boss_job", requestId, "completed", { status: ok ? "success" : "failed", elapsedMs, code: ok ? undefined : (error?.code || "extraction_failed") });
  const failure = { ...(error || { code: "extraction_failed", message: "Safari extraction failed." }), ...(diagnostics ? { diagnostics } : {}), ...(stack ? { stack } : {}) };
  waiter.resolve(ok ? { ok: true, job } : { ok: false, error: failure });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/application-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = applicationCreationWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired application creation request" });
  clearTimeout(waiter.timer);
  applicationCreationWaiters.delete(requestId);
  const elapsedMs = elapsedMsFor(requestId);
  finishRequestTime(requestId);
  logMCP("create_application", requestId, "completed", { status: ok ? "success" : "failed", elapsedMs, code: ok ? undefined : (error?.code || "creation_failed") });
  waiter.resolve(ok ? { ok: true, result } : { ok: false, error: error || { code: "creation_failed", message: "JobPipeline App failed to create the application." } });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/application-update-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = applicationUpdateWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired application update request" });
  clearTimeout(waiter.timer);
  applicationUpdateWaiters.delete(requestId);
  const elapsedMs = elapsedMsFor(requestId);
  finishRequestTime(requestId);
  logMCP("update_application", requestId, "completed", { status: ok ? "success" : "failed", elapsedMs, code: ok ? undefined : (error?.code || "update_failed") });
  waiter.resolve(ok ? { ok: true, result } : { ok: false, error: error || { code: "update_failed", message: "JobPipeline App failed to update the application." } });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/career-context-initialization-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = careerInitializationWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired Career Context initialization request" });
  clearTimeout(waiter.timer);
  careerInitializationWaiters.delete(requestId);
  const elapsedMs = elapsedMsFor(requestId);
  finishRequestTime(requestId);
  logMCP("initialize_career_context", requestId, "completed", { status: ok ? "success" : "failed", elapsedMs, code: ok ? undefined : (error?.code || "initialization_failed") });
  waiter.resolve(ok
    ? { ok: true, result }
    : { ok: false, error: error || { code: "initialization_failed", message: "JobPipeline App failed to initialize Career Context." } });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/career-context-patch-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = careerPatchWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired Career Context update request" });
  clearTimeout(waiter.timer); careerPatchWaiters.delete(requestId);
  const elapsedMs = elapsedMsFor(requestId); finishRequestTime(requestId);
  logMCP(waiter.type, requestId, "completed", { status: ok ? "success" : "failed", elapsedMs, code: ok ? undefined : (error?.code || "update_failed") });
  waiter.resolve(ok ? { ok: true, result } : { ok: false, error: error || { code: "update_failed", message: "JobPipeline App failed to update Career Context." } });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/inbox-conversion-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = inboxConversionWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired Inbox conversion request" });
  clearTimeout(waiter.timer);
  inboxConversionWaiters.delete(requestId);
  const elapsedMs = elapsedMsFor(requestId);
  finishRequestTime(requestId);
  logMCP("convert_inbox_to_application", requestId, "completed", { status: ok ? "success" : "failed", elapsedMs, code: ok ? undefined : (error?.code || "conversion_failed") });
  waiter.resolve(ok
    ? { ok: true, result }
    : { ok: false, error: error || { code: "conversion_failed", message: "JobPipeline App failed to convert the Inbox item." } });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/inbox-deletion-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = inboxDeletionWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired Inbox deletion request" });
  clearTimeout(waiter.timer);
  inboxDeletionWaiters.delete(requestId);
  const elapsedMs = elapsedMsFor(requestId);
  finishRequestTime(requestId);
  logMCP("delete_inbox_items", requestId, "completed", { status: ok ? "success" : "failed", elapsedMs, code: ok ? undefined : (error?.code || "inbox_deletion_failed") });
  waiter.resolve(ok
    ? { ok: true, result }
    : { ok: false, error: error || { code: "inbox_deletion_failed", message: "JobPipeline App failed to delete the Inbox items." } });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/posting-replacement-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = postingReplacementWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired posting replacement request" });
  clearTimeout(waiter.timer);
  postingReplacementWaiters.delete(requestId);
  waiter.resolve(ok ? { ok: true, result } : { ok: false, error: error || { code: "posting_replacement_failed", message: "Posting replacement failed." } });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/event-deletion-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = eventDeletionWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired event deletion request" });
  clearTimeout(waiter.timer);
  eventDeletionWaiters.delete(requestId);
  waiter.resolve(ok ? { ok: true, result } : { ok: false, error: error || { code: "event_deletion_failed", message: "Event deletion failed." } });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/inbox-status-update-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = inboxStatusWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired Inbox status request" });
  clearTimeout(waiter.timer);
  inboxStatusWaiters.delete(requestId);
  finishRequestTime(requestId);
  waiter.resolve(ok ? { ok: true, result } : { ok: false, error: error || { code: "inbox_status_update_failed", message: "Inbox status update failed." } });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/application-read-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = applicationReadWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired application read request" });
  clearTimeout(waiter.timer);
  applicationReadWaiters.delete(requestId);
  const type = waiter.type || "read";
  const elapsedMs = elapsedMsFor(requestId);
  finishRequestTime(requestId);
  logMCP(type, requestId, "completed", { status: ok ? "success" : "failed", elapsedMs, code: ok ? undefined : (error?.code || "read_failed") });
  waiter.resolve(ok ? { ok: true, result } : { ok: false, error: error || { code: "read_failed", message: "JobPipeline App failed to read the current project." } });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/mirroring-frame-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, metadata, image_base64: imageBase64, error } = req.body || {};
  const waiter = mirroringFrameWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired mirroring frame request" });
  clearTimeout(waiter.timer);
  mirroringFrameWaiters.delete(requestId);
  const elapsedMs = elapsedMsFor(requestId);
  finishRequestTime(requestId);
  if (!ok) {
    const failure = error || { code: "capture_failed", message: "JobPipeline App failed to capture the iPhone Mirroring frame." };
    logMCP("capture_current_iphone_frame", requestId, "completed", { status: "failed", elapsedMs, code: failure.code || "unknown" });
    waiter.resolve({ ok: false, error: failure });
    return res.status(202).json({ accepted: true });
  }
  if (typeof imageBase64 !== "string" || !metadata || typeof metadata !== "object") {
    logMCP("capture_current_iphone_frame", requestId, "completed", { status: "failed", elapsedMs, code: "invalid_capture_result" });
    waiter.resolve({ ok: false, error: { code: "invalid_capture_result", message: "JobPipeline App returned an invalid image capture result." } });
    return res.status(202).json({ accepted: true });
  }
  const image = Buffer.from(imageBase64, "base64");
  const isPNG = image.length >= 24 && image.subarray(0, 8).toString("hex") === "89504e470d0a1a0a";
  if (!isPNG || image.length > MAX_MIRRORING_FRAME_BYTES) {
    const code = image.length > MAX_MIRRORING_FRAME_BYTES ? "image_too_large" : "invalid_capture_result";
    logMCP("capture_current_iphone_frame", requestId, "completed", { status: "failed", elapsedMs, code });
    waiter.resolve({ ok: false, error: { code, message: code === "image_too_large" ? "截图超过 MCP 传输大小限制。" : "JobPipeline App returned invalid PNG bytes." } });
    return res.status(202).json({ accepted: true });
  }
  logMCP("capture_current_iphone_frame", requestId, "completed", { status: "success", elapsedMs, detail: `${image.length} bytes` });
  waiter.resolve({ ok: true, imageBase64, metadata });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/mirroring-page-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, metadata, image_base64: imageBase64, error } = req.body || {};
  const waiter = mirroringPageWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired mirroring page request" });
  clearTimeout(waiter.timer);
  mirroringPageWaiters.delete(requestId);
  const elapsedMs = elapsedMsFor(requestId);
  finishRequestTime(requestId);
  if (!ok) {
    const failure = error || { code: "capture_failed", message: "JobPipeline App failed to capture the iPhone Mirroring page." };
    logMCP("capture_current_iphone_page", requestId, "completed", { status: "failed", elapsedMs, code: failure.code || "unknown" });
    waiter.resolve({ ok: false, error: failure });
    return res.status(202).json({ accepted: true });
  }
  if (typeof imageBase64 !== "string" || !metadata || typeof metadata !== "object") {
    logMCP("capture_current_iphone_page", requestId, "completed", { status: "failed", elapsedMs, code: "invalid_capture_result" });
    waiter.resolve({ ok: false, error: { code: "invalid_capture_result", message: "JobPipeline App returned an invalid long-image capture result." } });
    return res.status(202).json({ accepted: true });
  }
  const image = Buffer.from(imageBase64, "base64");
  const isPNG = image.length >= 24 && image.subarray(0, 8).toString("hex") === "89504e470d0a1a0a";
  if (!isPNG || image.length > MAX_MIRRORING_FRAME_BYTES) {
    const code = image.length > MAX_MIRRORING_FRAME_BYTES ? "image_too_large" : "invalid_capture_result";
    logMCP("capture_current_iphone_page", requestId, "completed", { status: "failed", elapsedMs, code });
    waiter.resolve({ ok: false, error: { code, message: code === "image_too_large" ? "长截图超过 MCP 传输大小限制。" : "JobPipeline App returned invalid PNG bytes." } });
    return res.status(202).json({ accepted: true });
  }
  logMCP("capture_current_iphone_page", requestId, "completed", { status: "success", elapsedMs, detail: `${image.length} bytes` });
  waiter.resolve({ ok: true, imageBase64, metadata });
  return res.status(202).json({ accepted: true });
});
app.options("/internal/diagnostics/safari-probe/result", safariExtensionCors, (_req, res) => res.status(204).end());
app.post("/internal/diagnostics/safari-probe/result", safariExtensionCors, (req, res) => {
  const { requestId, workerInstanceId } = req.body || {};
  const waiter = safariProbeWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired Safari probe" });
  markSafariProbeState(requestId, "worker_pong", workerInstanceId ? `workerInstanceId=${workerInstanceId}` : "workerInstanceId unavailable");
  clearTimeout(waiter.timer);
  safariProbeWaiters.delete(requestId);
  waiter.resolve({ ok: true, requestId, result: "worker_pong", workerInstanceId: workerInstanceId || null, stages: waiter.stages });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/diagnostics/safari-probe", async (_req, res) => {
  const result = await requestSafariProbe();
  return res.status(result.ok ? 200 : 504).json(result);
});
app.post("/mcp", async (req, res) => {
  const server = createServer();
  const transport = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined });
  try {
    await server.connect(transport);
    await transport.handleRequest(req, res, req.body);
    res.once("close", () => Promise.allSettled([transport.close(), server.close()]));
  } catch (error) {
    console.error("MCP request failed:", error);
    if (!res.headersSent) res.status(500).json({ jsonrpc: "2.0", id: null, error: { code: -32603, message: "Internal server error" } });
  }
});
app.all("/mcp", (_req, res) => res.status(405).json({ jsonrpc: "2.0", id: null, error: { code: -32000, message: "Method not allowed" } }));
app.use((error, _req, res, _next) => {
  if (error instanceof SyntaxError && "body" in error) {
    return res.status(400).json({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error" } });
  }
  console.error("HTTP request failed:", error);
  return res.status(500).json({ jsonrpc: "2.0", id: null, error: { code: -32603, message: "Internal server error" } });
});
const listener = app.listen(PORT, HOST, () => console.log(`JobPipeline MCP listening at http://${HOST}:${PORT}/mcp`));
let shutdownInProgress = false;

function shutdown(reason) {
  if (shutdownInProgress) return;
  shutdownInProgress = true;
  console.log(`JobPipeline MCP shutting down: ${reason}`);
  listener.close((error) => {
    if (error) {
      console.error("JobPipeline MCP shutdown failed:", error);
      process.exit(1);
    }
    process.exit(0);
  });
  setTimeout(() => process.exit(0), 3_000).unref();
}

process.on("SIGTERM", () => shutdown("SIGTERM"));
process.on("SIGINT", () => shutdown("SIGINT"));

if (process.env.JOBPIPELINE_APP_MANAGED === "1") {
  process.stdin.resume();
  process.stdin.once("end", () => shutdown("app manager stdin closed"));
  process.stdin.once("error", (error) => {
    console.error("JobPipeline MCP managed stdin failed:", error);
    shutdown("app manager stdin error");
  });
}
