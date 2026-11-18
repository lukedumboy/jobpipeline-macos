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
const applicationCreationByIdempotencyKey = new Map();
const APPLICATION_CREATION_TIMEOUT_MS = 35_000;
const applicationReadWaiters = new Map();
const APPLICATION_READ_TIMEOUT_MS = 10_000;
const BRIDGE_TOKEN = process.env.JOBPIPELINE_BRIDGE_TOKEN || null;
const safariProbeWaiters = new Map();
const SAFARI_PROBE_TIMEOUT_MS = 10_000;
const RATING_VALUES = ["A+", "A", "A-", "B+", "B", "B-", "C"];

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
function trace(requestId, state) { console.log(`[extract:${requestId || "unknown"}] ${state}`); }
function markState(requestId, state, detail = "") { const waiter = extractionWaiters.get(requestId); if (waiter) { waiter.lastState = state; waiter.lastDetail = detail; } trace(requestId, state); }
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
function traceCreation(requestId, state, detail = "") { console.log(`[create:${requestId || "unknown"}] ${state}${detail ? ` ${detail}` : ""}`); }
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
function requestApplicationCreation(payload) {
  const key = creationIdempotencyKey(payload);
  const existing = applicationCreationByIdempotencyKey.get(key);
  if (existing) return existing.promise;
  const requestId = crypto.randomUUID();
  let resolvePromise;
  const promise = new Promise((resolve) => { resolvePromise = resolve; });
  applicationCreationByIdempotencyKey.set(key, { promise });
  trimCreationCache();
  const timer = setTimeout(() => {
    const waiter = applicationCreationWaiters.get(requestId);
    if (!waiter) return;
    applicationCreationWaiters.delete(requestId);
    const queuedIndex = pendingExtractions.findIndex((request) => request.requestId === requestId);
    if (queuedIndex >= 0) pendingExtractions.splice(queuedIndex, 1);
    traceCreation(requestId, "timeout");
    resolvePromise({ ok: false, error: { code: "timeout", message: "等待 JobPipeline App 创建岗位记录超时。", last_state: waiter.lastState } });
  }, APPLICATION_CREATION_TIMEOUT_MS);
  applicationCreationWaiters.set(requestId, { resolve: resolvePromise, timer, lastState: "queued" });
  pendingExtractions.push({ requestId, type: "create_application", payload: { posting: payload.posting, assessment: payload.assessment, tracking: payload.tracking, event: payload.event || null } });
  traceCreation(requestId, "queued");
  return promise;
}
function requestApplicationUpdate(payload) {
  const key = payload.idempotency_key || crypto.createHash("sha256").update(stableJSONStringify(payload)).digest("hex");
  const existing = applicationUpdateByIdempotencyKey.get(key); if (existing) return existing.promise;
  const requestId = crypto.randomUUID(); let resolvePromise;
  const promise = new Promise((resolve) => { resolvePromise = resolve; }); applicationUpdateByIdempotencyKey.set(key, { promise }); trimUpdateCache();
  const timer = setTimeout(() => { const waiter = applicationUpdateWaiters.get(requestId); if (!waiter) return; applicationUpdateWaiters.delete(requestId); const index = pendingExtractions.findIndex((request) => request.requestId === requestId); if (index >= 0) pendingExtractions.splice(index, 1); traceCreation(requestId, "update_timeout"); resolvePromise({ ok: false, error: { code: "timeout", message: "等待 JobPipeline App 更新岗位记录超时。" } }); }, APPLICATION_CREATION_TIMEOUT_MS);
  applicationUpdateWaiters.set(requestId, { resolve: resolvePromise, timer }); pendingExtractions.push({ requestId, type: "update_application", payload }); traceCreation(requestId, "update_queued"); return promise;
}
function updateOperations(patch) {
  const allowed = { posting: { job: ["title","salary_text","location_text","experience_text","education_text","description","page_tags"], company: ["name","short_name","size_text","industry_text","financing_text"], recruiter: ["name","title","company_text"], workplace: ["address_text"], metadata: ["source_url","extracted_at","status","schema_version","missing_fields","errors"] }, assessment: ["rating","notes"], tracking: ["status","stage","priority","applied_date","next_follow_up","contact_text","source_text"] };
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
function schemaModule(module) {
  const definitions = APPLICATION_SCHEMA.$defs;
  const workflowRules = {
    application_schema_version: APPLICATION_SCHEMA.properties.schema_version.const,
    rules: [
      { rule: "extract_boss_job is read-only", server_enforced: true, detail: "岗位提取不会创建 Application 或 Event。" },
      { rule: "search before create", server_enforced: false, detail: "客户端应先用 search_applications 查询；服务端仍会按规范化 BOSS source_url 阻止精确重复创建。" },
      { rule: "update existing records", server_enforced: true, detail: "update_application 只能更新已存在的 application_id，不能创建新记录。" },
      { rule: "real-world events are explicit", server_enforced: true, detail: "Application 创建或更新仅在请求提供 event 时追加 Event；提取岗位本身不会被视为投递。首次设置 tracking.applied_date 时，服务端要求同一请求提供 event。" },
      { rule: "preserve application history", server_enforced: true, detail: "update_application 只会应用允许且明确提供的字段；Posting 更新不会改写 Assessment 或 Tracking。已有 tracking.applied_date 不能通过 MCP 覆盖。" },
      { rule: "revision check", server_enforced: true, detail: "提供 expected_revision 时，必须与 get_application 返回的 revision 一致，否则拒绝过期写入。" },
      { rule: "idempotent retries", server_enforced: true, detail: "create_application 与 update_application 接受 idempotency_key；重试同一请求应复用同一键。创建还会以规范化 BOSS source_url 做持久化精确查重。" },
    ],
  };
  switch (module) {
    case "application": return { module, schema_version: APPLICATION_SCHEMA.properties.schema_version.const, json_schema: APPLICATION_SCHEMA };
    case "posting": return { module, application_schema_version: APPLICATION_SCHEMA.properties.schema_version.const, shared_definitions: { nullableString: definitions.nullableString }, json_schema: definitions.posting };
    case "assessment": return { module, application_schema_version: APPLICATION_SCHEMA.properties.schema_version.const, allowed_rating_values_for_mcp_writes: RATING_VALUES, json_schema: definitions.assessment };
    case "tracking": return { module, application_schema_version: APPLICATION_SCHEMA.properties.schema_version.const, json_schema: definitions.tracking };
    case "event": return { module, schema_version: null, json_schema: { type: "object", additionalProperties: false, required: ["id", "application_id", "date", "type", "detail", "source"], properties: { id: { type: "string", pattern: "^evt_[0-9]+$" }, application_id: { type: "string", pattern: "^app_[0-9]+$" }, date: { type: "string", format: "date" }, type: { type: "string", minLength: 1 }, detail: { type: ["string", "null"] }, source: { type: "string" } } }, validation_note: "Event type is an open non-empty string. The App verifies that application_id refers to an existing Application." };
    case "workflows": return { module, ...workflowRules };
    default: throw new Error(`Unsupported schema module: ${module}`);
  }
}
function traceRead(requestId, state, detail = "") { console.log(`[read:${requestId || "unknown"}] ${state}${detail ? ` ${detail}` : ""}`); }
function requestApplicationRead(type, payload) {
  const requestId = crypto.randomUUID();
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      const waiter = applicationReadWaiters.get(requestId);
      if (!waiter) return;
      applicationReadWaiters.delete(requestId);
      const queuedIndex = pendingExtractions.findIndex((request) => request.requestId === requestId);
      if (queuedIndex >= 0) pendingExtractions.splice(queuedIndex, 1);
      traceRead(requestId, "timeout", type);
      resolve({ ok: false, error: { code: "timeout", message: "等待 JobPipeline App 读取当前项目超时。", last_state: waiter.lastState } });
    }, APPLICATION_READ_TIMEOUT_MS);
    applicationReadWaiters.set(requestId, { resolve, timer, lastState: "queued" });
    pendingExtractions.push({ requestId, type, payload });
    traceRead(requestId, "queued", type);
  });
}
function requestExtraction(url, debug = false) {
  const requestId = crypto.randomUUID(); pendingExtractions.push({ requestId, url, debug }); trace(requestId, "queued");
  return new Promise((resolve) => { const timer = setTimeout(() => { const waiter = extractionWaiters.get(requestId); extractionWaiters.delete(requestId); trace(requestId, "timeout"); resolve({ ok: false, error: { code: "timeout", message: "等待本地 JobPipeline App 或 Safari 提取结果超时。", lastState: waiter?.lastState || "queued", ...(waiter?.lastDetail ? { lastDetail: waiter.lastDetail } : {}) } }); }, EXTRACTION_TIMEOUT_MS); extractionWaiters.set(requestId, { resolve, timer, lastState: "queued", lastDetail: url }); });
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

function createServer() {
  const server = new McpServer({ name: "jobpipeline-mcp", version: "0.1.0" });
  server.registerTool("get_jobpipeline_schema", {
    description: "Returns the authoritative JobPipeline schema or workflow contract for a module. Use this before constructing create_application or update_application requests; it is read-only.",
    inputSchema: {
      module: z.enum(["application", "posting", "assessment", "tracking", "event", "workflows"]).optional().describe("Schema module; defaults to application"),
    },
  }, async ({ module = "application" }) => {
    const result = schemaModule(module);
    return { structuredContent: result, content: [{ type: "text", text: JSON.stringify(result) }] };
  });
  server.registerTool("ping_jobpipeline", {
    description: "Checks whether the local, read-only JobPipeline MCP service is available.",
    inputSchema: {},
  }, async () => ({
    structuredContent: {
      service: "JobPipeline MCP",
      status: "ok",
      version: "0.1.0",
      capabilities: ["ping_jobpipeline", "extract_boss_job", "create_application", "update_application", "search_applications", "get_application", "get_jobpipeline_schema"],
    },
    content: [{ type: "text", text: JSON.stringify({ service: "JobPipeline MCP", status: "ok", version: "0.1.0", capabilities: ["ping_jobpipeline", "extract_boss_job", "create_application", "update_application", "search_applications", "get_application", "get_jobpipeline_schema"] }) }],
  }));
  server.registerTool("extract_boss_job", { description: "Reads one BOSS job detail page through the local JobPipeline Safari extension. Read-only; only https://*.zhipin.com URLs are allowed.", inputSchema: { url: z.string().url().describe("BOSS job-detail HTTPS URL"), debug: z.boolean().optional().describe("Keep a failed temporary Safari tab open for manual inspection") } }, async ({ url, debug = false }) => {
    if (!isAllowedBossURL(url)) return { isError: true, content: [{ type: "text", text: JSON.stringify({ error: { code: "invalid_url", message: "Only https://*.zhipin.com URLs are allowed." } }) }] };
    const result = await requestExtraction(url, debug);
    return result.ok ? { structuredContent: result.job, content: [{ type: "text", text: JSON.stringify(result.job) }] } : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  const nullableString = z.string().nullable();
  const postingSchema = z.object({
    job: z.object({ title: nullableString, salary_text: nullableString, location_text: nullableString, experience_text: nullableString, education_text: nullableString, description: nullableString, page_tags: z.array(z.string()).nullable() }),
    company: z.object({ name: nullableString, short_name: nullableString, size_text: nullableString, industry_text: nullableString, financing_text: nullableString }),
    recruiter: z.object({ name: nullableString, title: nullableString, company_text: nullableString }),
    workplace: z.object({ address_text: nullableString }),
    metadata: z.object({ source_url: nullableString, extracted_at: nullableString, status: z.enum(["success", "partial", "blocked", "error"]), schema_version: nullableString, missing_fields: z.array(z.string()), errors: z.array(z.string()) }),
  });
  const dateString = z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "Expected YYYY-MM-DD").nullable();
  const optionalNullableString = z.string().nullable().optional();
  const optionalDateString = z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "Expected YYYY-MM-DD").nullable().optional();
  const updatePatchSchema = z.object({
    posting: z.object({
      job: z.object({ title: optionalNullableString, salary_text: optionalNullableString, location_text: optionalNullableString, experience_text: optionalNullableString, education_text: optionalNullableString, description: optionalNullableString, page_tags: z.array(z.string()).nullable().optional() }).strict().optional(),
      company: z.object({ name: optionalNullableString, short_name: optionalNullableString, size_text: optionalNullableString, industry_text: optionalNullableString, financing_text: optionalNullableString }).strict().optional(),
      recruiter: z.object({ name: optionalNullableString, title: optionalNullableString, company_text: optionalNullableString }).strict().optional(),
      workplace: z.object({ address_text: optionalNullableString }).strict().optional(),
      metadata: z.object({ source_url: optionalNullableString, extracted_at: optionalNullableString, status: z.enum(["success", "partial", "blocked", "error"]).nullable().optional(), schema_version: optionalNullableString, missing_fields: z.array(z.string()).optional(), errors: z.array(z.string()).optional() }).strict().optional(),
    }).strict().optional(),
    assessment: z.object({ rating: z.enum(RATING_VALUES).nullable().optional(), notes: optionalNullableString }).strict().optional(),
    tracking: z.object({ status: z.enum(["applied", "active", "offer", "rejected", "paused", "withdrawn"]).optional(), stage: optionalNullableString, priority: z.enum(["high", "medium", "low", "watch"]).optional(), applied_date: optionalDateString, next_follow_up: optionalDateString, contact_text: optionalNullableString, source_text: optionalNullableString }).strict().optional(),
  }).strict().refine((patch) => Object.values(patch).some((section) => section && Object.keys(section).length > 0), "patch must contain at least one supported field");
  server.registerTool("create_application", {
    description: "Creates one Application Schema v2 record in the JobPipeline project currently open in the macOS App. This mutates local job-search data; only use when the user explicitly requested creation. This does not infer an application or event from extraction alone.",
    inputSchema: {
      posting: postingSchema,
      assessment: z.object({ rating: nullableString, notes: nullableString }),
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
    description: "Updates only explicitly provided, schema-approved fields of an existing Application Schema v2 record in the currently open JobPipeline project. Read the get_jobpipeline_schema workflow contract first; provide expected_revision from get_application and an idempotency_key for a retry. An optional event records a real-world action only.",
    inputSchema: { application_id: z.string().regex(/^app_[0-9]+$/), patch: updatePatchSchema.describe("Nested partial patch. Only documented posting, assessment, and tracking fields are accepted."), posting_mode: z.enum(["fill_missing", "replace_provided"]).optional(), expected_revision: z.string().nullable().optional(), event: z.object({ date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/), type: z.string().min(1), detail: nullableString, source: z.string().min(1) }).optional(), idempotency_key: z.string().min(1).max(128).optional() },
  }, async (payload) => {
    let updatePayload;
    try { updatePayload = { application_id: payload.application_id, operations: updateOperations(payload.patch), posting_mode: payload.posting_mode || "fill_missing", expected_revision: payload.expected_revision, event: payload.event }; }
    catch (error) { return { isError: true, content: [{ type: "text", text: JSON.stringify({ code: "validation_error", message: error.message }) }] }; }
    const result = await requestApplicationUpdate({ ...updatePayload, idempotency_key: payload.idempotency_key });
    return result.ok ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] } : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  server.registerTool("search_applications", {
    description: "用于查找或筛选当前 JobPipeline 项目的岗位记录。返回简洁摘要，不包含完整 JD 和 Notes。",
    inputSchema: {
      query: z.string().optional().describe("Searches company OR role by case-insensitive substring"),
      company: z.string().optional().describe("Case-insensitive company-name substring"),
      rating: z.string().optional().describe("Exact Assessment.rating match"),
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
    description: "根据 Application ID 获取完整岗位资料、评估、跟踪信息及关联事件。适用于深入分析、复盘和准备更新已有岗位。",
    inputSchema: { application_id: z.string().regex(/^app_[0-9]+$/).describe("Application Schema v2 ID") },
  }, async (payload) => {
    const result = await requestApplicationRead("get_application", payload);
    return result.ok
      ? { structuredContent: result.result, content: [{ type: "text", text: JSON.stringify(result.result) }] }
      : { isError: true, structuredContent: result.error, content: [{ type: "text", text: JSON.stringify(result.error) }] };
  });
  return server;
}

const app = express();
app.use(express.json({ limit: "2mb" }));
app.get("/health", (_req, res) => res.json({ service: "JobPipeline MCP", status: "ok", version: "0.1.0" }));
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
  const request = pendingExtractions.shift();
  if (request?.type === "safari_probe") markSafariProbeState(request.requestId, "claimed");
  else if (request?.type === "create_application") {
    const waiter = applicationCreationWaiters.get(request.requestId);
    if (waiter) waiter.lastState = "claimed";
    traceCreation(request.requestId, "claimed");
  }
  else if (request?.type === "update_application") { traceCreation(request.requestId, "update_claimed"); }
  else if (request?.type === "search_applications" || request?.type === "get_application") {
    const waiter = applicationReadWaiters.get(request.requestId);
    if (waiter) waiter.lastState = "claimed";
    traceRead(request.requestId, "claimed", request.type);
  }
  else if (request) markState(request.requestId, "claimed");
  return request ? res.json(request) : res.status(204).end();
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
app.post("/internal/result", safariExtensionCors, (req, res) => { const { requestId, ok, job, error, diagnostics, stack } = req.body || {}; trace(requestId, "result_received", ok ? "success" : "failure"); const waiter = extractionWaiters.get(requestId); if (!waiter) return res.status(404).json({ error: "Unknown or expired request" }); clearTimeout(waiter.timer); extractionWaiters.delete(requestId); const failure = { ...(error || { code: "extraction_failed", message: "Safari extraction failed." }), ...(diagnostics ? { diagnostics } : {}), ...(stack ? { stack } : {}) }; waiter.resolve(ok ? { ok: true, job } : { ok: false, error: failure }); trace(requestId, "completed"); return res.status(202).json({ accepted: true }); });
app.post("/internal/application-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = applicationCreationWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired application creation request" });
  clearTimeout(waiter.timer);
  applicationCreationWaiters.delete(requestId);
  traceCreation(requestId, ok ? "completed" : "failed", ok ? "success" : (error?.code || "unknown"));
  waiter.resolve(ok ? { ok: true, result } : { ok: false, error: error || { code: "creation_failed", message: "JobPipeline App failed to create the application." } });
  return res.status(202).json({ accepted: true });
});
app.post("/internal/application-update-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {}; const waiter = applicationUpdateWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired application update request" }); clearTimeout(waiter.timer); applicationUpdateWaiters.delete(requestId);
  traceCreation(requestId, ok ? "update_completed" : "update_failed"); waiter.resolve(ok ? { ok: true, result } : { ok: false, error: error || { code: "update_failed", message: "JobPipeline App failed to update the application." } }); return res.status(202).json({ accepted: true });
});
app.post("/internal/application-read-result", requireBridgeAuthorization, (req, res) => {
  const { requestId, ok, result, error } = req.body || {};
  const waiter = applicationReadWaiters.get(requestId);
  if (!waiter) return res.status(404).json({ error: "Unknown or expired application read request" });
  clearTimeout(waiter.timer);
  applicationReadWaiters.delete(requestId);
  traceRead(requestId, ok ? "completed" : "failed", ok ? "success" : (error?.code || "unknown"));
  waiter.resolve(ok ? { ok: true, result } : { ok: false, error: error || { code: "read_failed", message: "JobPipeline App failed to read the current project." } });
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
