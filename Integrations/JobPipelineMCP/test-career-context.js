const { spawn } = require("child_process");
const assert = require("node:assert/strict");
const { Client } = require("@modelcontextprotocol/sdk/client/index.js");
const { StreamableHTTPClientTransport } = require("@modelcontextprotocol/sdk/client/streamableHttp.js");

const port = String(34_000 + Math.floor(Math.random() * 500));
const token = "career-context-fixture-token";
const base = `http://127.0.0.1:${port}`;
let child;
let client;

const sleep = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

async function waitForResponse(url, options = {}, attempts = 80) {
  for (let attempt = 0; attempt < attempts; attempt += 1) {
    const response = await fetch(url, options);
    if (response.status !== 204) return response;
    await sleep(25);
  }
  throw new Error(`Timed out waiting for ${url}`);
}

async function verifySafariLocator() {
  const name = "locate_safari_job_tab";
  const args = {
    inbox_id: "inbox_9001", expected_project_id: "project_1234567890abcdef12345678",
    expected_inbox_revision: "fixture-revision",
  };
  const bridgeHeaders = { "X-JobPipeline-Bridge-Token": token };
  const claim = async () => (await waitForResponse(`${base}/internal/next`, { headers: bridgeHeaders })).json();
  const send = async (action, correlation, result) => fetch(`${base}/internal/safari-tab-locator/${action}`, {
    method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ ...correlation, ...(result && { result }) }),
  });
  const pending = client.callTool({ name, arguments: args });
  const { requestId, callbackToken, type, payload, deadlineMs } = await claim();
  const correlation = { requestId, callbackToken };
  const matched = { status: "matched", tab_activated: true, window_focused: true };
  assert.equal(type, name);
  assert.deepEqual(payload, args);
  assert(deadlineMs > Date.now());
  assert.equal((await send("activate", { ...correlation, callbackToken: "a".repeat(64) })).status, 403);
  assert.equal((await send("result", correlation, { status: "matched" })).status, 400);
  assert.equal((await send("result", correlation, matched)).status, 409);
  assert.equal((await send("activate", correlation)).status, 204);
  assert.equal((await send("activate", correlation)).status, 409);
  assert.equal((await send("result", correlation, matched)).status, 202);
  assert.equal((await send("result", correlation, matched)).status, 404);
  assert.deepEqual((await pending).structuredContent, { ...matched, request_id: requestId, inbox_id: args.inbox_id });

  const expiry = client.callTool({ name, arguments: args });
  const expired = await claim();
  const queuedExpiry = client.callTool({ name, arguments: args });
  assert.equal((await expiry).structuredContent.status, "timeout");
  assert.equal((await queuedExpiry).structuredContent.status, "timeout");
  assert.equal((await fetch(`${base}/internal/next`, { headers: bridgeHeaders })).status, 204);
  assert.equal((await send("activate", { requestId: expired.requestId, callbackToken: expired.callbackToken })).status, 404);
  assert.equal((await send("result", { requestId: expired.requestId, callbackToken: expired.callbackToken }, matched)).status, 404);

  for (const status of ["project_mismatch", "inbox_revision_conflict", "extension_unavailable", "permission_denied"]) {
    const failure = client.callTool({ name, arguments: args });
    const next = await claim();
    assert.equal((await send("result", { requestId: next.requestId, callbackToken: next.callbackToken }, { status })).status, 202);
    const result = await failure;
    assert.equal(result.isError, true);
    assert.equal(result.structuredContent.status, status);
  }
}

async function main() {
  child = spawn(process.execPath, ["server.js"], {
    cwd: __dirname,
    env: { ...process.env, JOBPIPELINE_MCP_PORT: port, JOBPIPELINE_BRIDGE_TOKEN: token },
    stdio: ["ignore", "pipe", "pipe"],
  });
  let startupOutput = "";
  child.stdout.on("data", (value) => { startupOutput += value; });
  child.stderr.on("data", (value) => { startupOutput += value; });

  for (let attempt = 0; attempt < 80; attempt += 1) {
    try {
      if ((await fetch(`${base}/health`)).ok) break;
    } catch (_) { }
    await sleep(25);
    if (attempt === 79) throw new Error(`MCP test server did not start: ${startupOutput}`);
  }

  client = new Client({ name: "jobpipeline-career-context-test", version: "0.1.0" });
  await client.connect(new StreamableHTTPClientTransport(new URL(`${base}/mcp`)));

  const instructions = client.getInstructions();
  for (const section of ["Analyze", "Apply", "Review / Update"]) {
    if (!instructions?.includes(section)) throw new Error(`Missing ${section} from the server initialization instructions`);
  }
  const tools = await client.listTools();
  for (const text of ["Source Fidelity", "existing Inbox item", "screenshots or text", "assessment.notes"]) {
    assert.ok(instructions.includes(text), `Missing source fidelity instruction: ${text}`);
  }
  const discoveryFor = async (module) => {
    const response = await client.callTool({ name: "get_jobpipeline_schema", arguments: { module } });
    assert.ok(!response.isError, `Failed to discover ${module} schema`);
    return response.structuredContent;
  };
  const applicationSchema = (await discoveryFor("application")).json_schema;
  const postingSpec = (await discoveryFor("posting")).json_schema;
  assert.deepEqual(applicationSchema.$defs.posting, postingSpec);
  const workflow = (await discoveryFor("workflows")).rules.find(({ rule }) => rule === "posting source fidelity");
  assert.equal(workflow?.server_enforced, false);
  assert.ok(workflow.detail.includes(postingSpec.description));
  assert.ok(workflow.detail.includes(postingSpec.properties.job.properties.description.description));

  for (const name of ["create_application", "update_application"]) {
    const tool = tools.tools.find((item) => item.name === name);
    assert.ok(tool?.description.includes("assessment.notes"));
    const fields = name === "create_application"
      ? tool.inputSchema.properties
      : tool.inputSchema.properties.patch.properties;
    assert.equal(fields.posting.description, postingSpec.description);
    for (const [group, spec] of Object.entries(postingSpec.properties)) {
      for (const [field, definition] of Object.entries(spec.properties)) {
        assert.ok(definition.description, `Missing schema description for ${group}.${field}`);
        assert.equal(fields.posting.properties[group].properties[field].description, definition.description);
      }
    }
    assert.equal(fields.assessment.properties.notes.description, applicationSchema.$defs.assessment.properties.notes.description);
  }

  const names = new Set(tools.tools.map((tool) => tool.name));
  for (const name of ["get_career_context", "initialize_career_context", "update_candidate_profile", "update_matching_policy", "update_communication_policy", "append_career_event"]) {
    if (!names.has(name)) throw new Error(`${name} was not registered in tools/list`);
  }
  if (!names.has("extract_boss_job")) throw new Error("extract_boss_job was not registered");
  const extractionURL = "https://www.zhipin.com/mpa/html/weijd/weijd-job/test";
  const extractionCall = client.callTool({ name: "extract_boss_job", arguments: { url: extractionURL } });
  const extractionRequest = await waitForResponse(`${base}/internal/next`, { headers: { "X-JobPipeline-Bridge-Token": token } });
  const extraction = await extractionRequest.json();
  if (!extraction.requestId || extraction.url !== extractionURL) throw new Error("Unexpected extraction bridge request");
  const extractionCallback = await fetch(`${base}/internal/result`, {
    method: "POST",
    headers: { "content-type": "application/json", Origin: "safari-web-extension://014D20EF-D450-469E-B2E8-121C05375F78" },
    body: JSON.stringify({ requestId: extraction.requestId, ok: true, job: { status: "success", position: "Bridge test" } }),
  });
  if (extractionCallback.status !== 202 || (await extractionCall).structuredContent?.position !== "Bridge test") {
    throw new Error("Safari extraction callback did not reach the MCP client");
  }

  const toolByName = new Map(tools.tools.map((tool) => [tool.name, tool]));
  for (const status of ["open", "no_open_project"]) {
    const call = client.callTool({ name: "ping_jobpipeline", arguments: {} });
    const queued = await waitForResponse(`${base}/internal/next`, { headers: { "X-JobPipeline-Bridge-Token": token } });
    const request = await queued.json();
    if (request.type !== "get_project_metadata") throw new Error("Ping did not request project metadata.");
    const projectId = status === "open" ? "project_1234567890abcdef12345678" : null;
    const response = await fetch(`${base}/internal/application-read-result`, {
      method: "POST", headers: { "content-type": "application/json", "X-JobPipeline-Bridge-Token": token },
      body: JSON.stringify({ requestId: request.requestId, ok: true, result: { project_id: projectId, project_status: status } }),
    });
    if (response.status !== 202) throw new Error("Ping metadata callback failed.");
    const result = (await call).structuredContent;
    if (result.service !== "JobPipeline MCP" || result.status !== "ok" || result.project_id !== projectId || result.project_status !== status || !result.capabilities.includes("delete_application_event") || !result.capabilities.includes("locate_safari_job_tab")) throw new Error(`Unexpected ping: ${JSON.stringify(result)}`);
  }
  if (Object.keys(toolByName.get("get_career_context").inputSchema?.properties || {}).length !== 0) {
    throw new Error("get_career_context unexpectedly requires input fields.");
  }
  for (const name of ["update_candidate_profile", "update_matching_policy", "update_communication_policy", "append_career_event"]) {
    const properties = toolByName.get(name).inputSchema?.properties || {};
    for (const required of ["expected_project_id", "expected_revision", "idempotency_key", "actor", "change_reason"]) {
      if (!(required in properties)) throw new Error(`${name} is missing ${required} from its pre-registered schema.`);
    }
  }

  const patchCalls = [
    ["update_candidate_profile", { expected_project_id: "project_1234567890abcdef12345678", expected_revision: "career_rev_test", idempotency_key: "candidate-test", actor: "ai", change_reason: "fixture", profile_operations: [{ path: "basics.location", value: { type: "string", string: "Shanghai" } }] }],
    ["update_matching_policy", { expected_project_id: "project_1234567890abcdef12345678", expected_revision: "career_rev_test", idempotency_key: "policy-test", actor: "ai", change_reason: "fixture", policy_authorization: "none", policy_operations: [{ path: "salary_expectation", value: { type: "string", string: "30K" } }] }],
  ];
  for (const [name, arguments_] of patchCalls) {
    const call = client.callTool({ name, arguments: arguments_ });
    const queued = await waitForResponse(`${base}/internal/next`, { headers: { "X-JobPipeline-Bridge-Token": token } });
    const request = await queued.json();
    if (request.type !== name || request.payload.idempotency_key !== arguments_.idempotency_key) throw new Error(`Unexpected patch request: ${name}`);
    const success = name === "update_candidate_profile";
    const body = success ? { requestId: request.requestId, ok: true, result: { snapshot: { revision: "career_rev_new" }, event_id: "career_evt_1", idempotent_replay: false } } : { requestId: request.requestId, ok: false, error: { code: "authorization_required", message: "approval required" } };
    const callback = await fetch(`${base}/internal/career-context-patch-result`, { method: "POST", headers: { "content-type": "application/json", "X-JobPipeline-Bridge-Token": token }, body: JSON.stringify(body) });
    if (callback.status !== 202) throw new Error("Patch callback failed");
    const response = await call;
    if (success ? response.structuredContent?.snapshot?.revision !== "career_rev_new" : (!response.isError || response.structuredContent?.code !== "authorization_required")) throw new Error(`Patch result incorrect: ${name}`);
  }
  const triage = {
    ...patchCalls[1][1], idempotency_key: "auto-triage-test", policy_authorization: "explicit_user_approval",
    policy_operations: [
      { path: "auto_triage.enabled", value: { type: "boolean", boolean: true } },
      { path: "auto_triage.dismiss_below_score", value: { type: "integer", integer: 82 } },
    ],
  };
  for (const integer of [-1, 70.5, 101]) {
    const invalid = await client.callTool({ name: "update_matching_policy", arguments: { ...triage, policy_operations: [{ path: "auto_triage.dismiss_below_score", value: { type: "integer", integer } }] } });
    if (!invalid.isError) throw new Error("Invalid Auto-Triage threshold was accepted by MCP");
  }
  const triageCall = client.callTool({ name: "update_matching_policy", arguments: triage });
  const triageRequest = await waitForResponse(`${base}/internal/next`, { headers: { "X-JobPipeline-Bridge-Token": token } });
  const triageQueued = await triageRequest.json();
  if (triageQueued.type !== "update_matching_policy" || JSON.stringify(triageQueued.payload.policy_operations) !== JSON.stringify(triage.policy_operations)) {
    throw new Error("Auto-Triage operation fields did not reach the Bridge");
  }
  const autoTriage = { enabled: true, dismiss_below_score: 82 };
  const triageCallback = await fetch(`${base}/internal/career-context-patch-result`, {
    method: "POST", headers: { "content-type": "application/json", "X-JobPipeline-Bridge-Token": token },
    body: JSON.stringify({ requestId: triageQueued.requestId, ok: true, result: { snapshot: { policy: { auto_triage: autoTriage } } } }),
  });
  if (triageCallback.status !== 202 || (await triageCall).structuredContent?.snapshot?.policy?.auto_triage?.dismiss_below_score !== 82) {
    throw new Error("Auto-Triage patch response did not reach MCP");
  }
  const disabled = await client.callTool({ name: "append_career_event", arguments: { expected_project_id: "project_1234567890abcdef12345678", expected_revision: "career_rev_test", idempotency_key: "event-test", actor: "user", change_reason: "fixture", policy_authorization: "none", event: { type: "patched", changed_paths: ["basics.location"] } } });
  if (!disabled.isError || disabled.structuredContent?.code !== "FEATURE_NOT_ENABLED") throw new Error("append_career_event should remain disabled");
  const noWriteRequest = await fetch(`${base}/internal/next`, { headers: { "X-JobPipeline-Bridge-Token": token } });
  if (noWriteRequest.status !== 204) throw new Error("Disabled event tool entered bridge queue");

  const initializationPayload = {
    expected_project_id: "project_1234567890abcdef12345678",
    candidate_profile: { basics: { full_name: null, location: "Shanghai", current_title: null }, education: [], work_experience: [], projects: [], skills: [], languages: [], career_summary: null },
    matching_policy: { target_locations: ["Shanghai"], target_roles: [], salary_expectation: null, hard_constraints: [], preferences: [], rating_criteria: [] },
    idempotency_key: "initialization-test",
    actor: "ai",
    change_reason: "fixture user approval",
    policy_authorization: "none",
  };
  const initializationCall = client.callTool({ name: "initialize_career_context", arguments: initializationPayload });
  const initializationRequest = await waitForResponse(`${base}/internal/next`, { headers: { "X-JobPipeline-Bridge-Token": token } });
  const initialization = await initializationRequest.json();
  if (initialization.type !== "initialize_career_context" || initialization.payload?.idempotency_key !== "initialization-test") {
    throw new Error(`Unexpected initialization bridge request: ${JSON.stringify(initialization)}`);
  }
  const initializationCallback = await fetch(`${base}/internal/career-context-initialization-result`, {
    method: "POST",
    headers: { "content-type": "application/json", "X-JobPipeline-Bridge-Token": token },
    body: JSON.stringify({ requestId: initialization.requestId, ok: true, result: { snapshot: { revision: "career_rev_test", profile: initializationPayload.candidate_profile, policy: initializationPayload.matching_policy, updated_at: "2026-11-25T00:00:00.000Z" }, event_id: "career_evt_0001", idempotent_replay: false } }),
  });
  if (initializationCallback.status !== 202) throw new Error(`Career Context initialization callback failed: HTTP ${initializationCallback.status}`);
  const initializationResult = await initializationCall;
  if (initializationResult.structuredContent?.event_id !== "career_evt_0001" || initializationResult.structuredContent?.idempotent_replay !== false) {
    throw new Error(`Unexpected Career Context initialization result: ${JSON.stringify(initializationResult)}`);
  }

  const communicationPolicy = {
    schema_version: 1,
    general: { objective: "communicate_relevant_capabilities", guidelines: ["Use real experience"], constraints: ["no_fabricated_experience"] },
    scenarios: { initial_outreach: { style: "concise_practical", mention_personal_project_names: false, guidelines: ["Keep it brief"] } },
    channel_overrides: { boss: { initial_outreach: { max_chars: 180, default_salutation: "您好" } } },
  };
  const discovery = await client.callTool({ name: "get_jobpipeline_schema", arguments: { module: "communication_policy" } });
  assert.equal(discovery.structuredContent?.update_tool, "update_communication_policy");
  assert.deepEqual(discovery.structuredContent?.json_schema?.required, Object.keys(communicationPolicy));
  const pingCall = client.callTool({ name: "ping_jobpipeline", arguments: {} });
  const pingHeaders = { "content-type": "application/json", "X-JobPipeline-Bridge-Token": token };
  const pingRequest = await (await waitForResponse(`${base}/internal/next`, { headers: pingHeaders })).json();
  assert.equal(pingRequest.type, "get_project_metadata");
  const pingCallback = await fetch(`${base}/internal/application-read-result`, {
    method: "POST", headers: pingHeaders,
    body: JSON.stringify({ requestId: pingRequest.requestId, ok: true, result: { project_status: "open" } }),
  });
  assert.equal(pingCallback.status, 202);
  assert((await pingCall).structuredContent?.capabilities?.includes("update_communication_policy"));

  const readCall = client.callTool({ name: "get_career_context", arguments: {} });
  const queued = await waitForResponse(`${base}/internal/next`, { headers: { "X-JobPipeline-Bridge-Token": token } });
  const request = await queued.json();
  if (request.type !== "get_career_context" || JSON.stringify(request.payload) !== "{}") {
    throw new Error(`Unexpected Career Context bridge request: ${JSON.stringify(request)}`);
  }
  const callback = await fetch(`${base}/internal/application-read-result`, {
    method: "POST",
    headers: { "content-type": "application/json", "X-JobPipeline-Bridge-Token": token },
    body: JSON.stringify({
      requestId: request.requestId,
      ok: true,
      result: {
        project_id: "project_1234567890abcdef12345678",
        status: "initialized",
        initialized: true,
        revision: "career_rev_test",
        candidate_profile: { basics: {}, education: [], work_experience: [], projects: [], skills: [], languages: [], career_summary: null },
        matching_policy: { target_locations: [], target_roles: [], salary_expectation: null, hard_constraints: [], preferences: [], rating_criteria: [], auto_triage: autoTriage },
        communication_policy: communicationPolicy,
      },
    }),
  });
  if (callback.status !== 202) throw new Error(`Career Context mock bridge callback failed: HTTP ${callback.status}`);
  const readResult = await readCall;
  if (readResult.structuredContent?.revision !== "career_rev_test" || readResult.structuredContent?.initialized !== true || readResult.structuredContent?.matching_policy?.auto_triage?.dismiss_below_score !== 82) {
    throw new Error(`Unexpected Career Context read result: ${JSON.stringify(readResult)}`);
  }

  assert.deepEqual(readResult.structuredContent?.communication_policy, communicationPolicy);
  const replacement = {
    ...communicationPolicy,
    channel_overrides: { boss: { initial_outreach: { max_chars: 160, default_salutation: "你好" } } },
  };
  const communicationUpdate = {
    expected_project_id: readResult.structuredContent.project_id,
    expected_revision: readResult.structuredContent.revision,
    idempotency_key: "communication-policy-test",
    actor: "ai",
    change_reason: "User explicitly requested changing long-term outreach preferences",
    policy_authorization: "explicit_user_approval",
    communication_policy: replacement,
  };
  for (const invalid of [
    { ...communicationUpdate, policy_authorization: "none" },
    { ...communicationUpdate, communication_policy: { schema_version: 1 } },
  ]) {
    assert((await client.callTool({ name: "update_communication_policy", arguments: invalid })).isError);
  }
  const headers = { "content-type": "application/json", "X-JobPipeline-Bridge-Token": token };
  const updatedSnapshot = { revision: "career_rev_communication", communication_policy: replacement };
  for (const replay of [false, true]) {
    const call = client.callTool({ name: "update_communication_policy", arguments: communicationUpdate });
    const queued = await (await waitForResponse(`${base}/internal/next`, { headers })).json();
    assert.equal(queued.type, "update_communication_policy");
    assert.deepEqual(queued.payload, communicationUpdate);
    const callback = await fetch(`${base}/internal/career-context-patch-result`, {
      method: "POST", headers,
      body: JSON.stringify({ requestId: queued.requestId, ok: true, result: { snapshot: updatedSnapshot, event_id: "career_evt_0003", idempotent_replay: replay } }),
    });
    assert.equal(callback.status, 202);
    const result = await call;
    assert.deepEqual(result.structuredContent?.snapshot, updatedSnapshot);
    assert.equal(result.structuredContent?.idempotent_replay, replay);
  }
  const staleCall = client.callTool({ name: "update_communication_policy", arguments: { ...communicationUpdate, idempotency_key: "communication-stale-test" } });
  const staleRequest = await (await waitForResponse(`${base}/internal/next`, { headers })).json();
  assert.equal(staleRequest.payload.expected_revision, communicationUpdate.expected_revision);
  const staleCallback = await fetch(`${base}/internal/career-context-patch-result`, {
    method: "POST", headers,
    body: JSON.stringify({ requestId: staleRequest.requestId, ok: false, error: { code: "revision_conflict" } }),
  });
  assert.equal(staleCallback.status, 202);
  const stale = await staleCall;
  assert(stale.isError);
  assert.equal(stale.structuredContent?.code, "revision_conflict");

  const rereadCall = client.callTool({ name: "get_career_context", arguments: {} });
  const reread = await (await waitForResponse(`${base}/internal/next`, { headers })).json();
  assert.equal(reread.type, "get_career_context");
  const rereadCallback = await fetch(`${base}/internal/application-read-result`, {
    method: "POST", headers,
    body: JSON.stringify({ requestId: reread.requestId, ok: true, result: { ...readResult.structuredContent, ...updatedSnapshot } }),
  });
  assert.equal(rereadCallback.status, 202);
  const rereadResult = await rereadCall;
  assert.equal(rereadResult.structuredContent?.revision, updatedSnapshot.revision);
  assert.deepEqual(rereadResult.structuredContent?.communication_policy, replacement);

  for (const code of ["not_initialized", "migration_required", "no_project_open"]) {
    const errorCall = client.callTool({ name: "get_career_context", arguments: {} });
    const errorRequest = await waitForResponse(`${base}/internal/next`, { headers: { "X-JobPipeline-Bridge-Token": token } });
    const errorCallback = await fetch(`${base}/internal/application-read-result`, {
      method: "POST",
      headers: { "content-type": "application/json", "X-JobPipeline-Bridge-Token": token },
      body: JSON.stringify({ requestId: (await errorRequest.json()).requestId, ok: false, error: { code, message: `fixture ${code}` } }),
    });
    if (errorCallback.status !== 202) throw new Error(`Career Context ${code} callback failed: HTTP ${errorCallback.status}`);
    const errorResult = await errorCall;
    if (!errorResult.isError || errorResult.structuredContent?.code !== code) {
      throw new Error(`Career Context ${code} was not preserved: ${JSON.stringify(errorResult)}`);
    }
  }

  {
    const documentContract = await discoveryFor("career_document");
    assert.equal(documentContract.workflow.server_enforced, false);
    assert.equal(documentContract.operations.list_career_documents.includes_markdown, false);
    assert.match(documentContract.create_idempotency, /running JobPipeline App process/);
    const project_id = "project_1234567890abcdef12345678";
    const markdown = "\uFEFF# Private-P29-fixture\r\n经验 and English  \r\n";
    const summary = { id: "81458F19-E0ED-4803-ACB7-141E486FCE8E", title: "Fixture", revision: "revision1", updated_at: "2026-01-01T00:00:00Z" };
    const document = { ...summary, markdown };
    const target = { expected_project_id: project_id, document_id: summary.id, expected_revision: summary.revision };
    const bridgeHeaders = { "X-JobPipeline-Bridge-Token": token };
    const callback = (headers, body) => fetch(`${base}/internal/application-read-result`, {
      method: "POST", headers: { "Content-Type": "application/json", ...headers }, body: JSON.stringify(body),
    });
    for (const [name, args, result, errorCode] of [
      ["list_career_documents", {}, { project_id, total: 1, documents: [summary] }],
      ["get_career_document", { document_id: summary.id }, { project_id, document }],
      ["create_career_document", { expected_project_id: project_id, title: summary.title, markdown, idempotency_key: "fixture" }, { project_id, document }],
      ["update_career_document", { ...target, patch: { markdown: markdown.replace("fixture", "updated fixture") } }, { project_id, document: { ...document, markdown: markdown.replace("fixture", "updated fixture") } }],
      ["update_career_document", { ...target, patch: { markdown: "" } }, { project_id, document: { ...document, markdown: "" } }],
      ["update_career_document", { ...target, patch: { title: "Renamed" } }, null, "revision_conflict"],
      ["delete_career_document", target, { project_id, document_id: summary.id, deleted: true }],
    ]) {
      assert.ok(tools.tools.some((tool) => tool.name === name));
      const pending = client.callTool({ name, arguments: args });
      const request = await (await waitForResponse(`${base}/internal/next`, { headers: bridgeHeaders })).json();
      assert.equal(request.type, name);
      assert.deepEqual(request.payload, args);
      assert.ok(request.deadlineMs > Date.now());
      const error = { code: errorCode, message: "Fixture failure" };
      const body = errorCode ? { requestId: request.requestId, ok: false, error } : { requestId: request.requestId, ok: true, result };
      assert.ok([401, 403].includes((await callback({}, body)).status));
      assert.equal((await callback(bridgeHeaders, body)).status, 202);
      assert.equal((await callback(bridgeHeaders, body)).status, 404);
      const response = await pending;
      assert.equal(Boolean(response.isError), Boolean(errorCode));
      assert.deepEqual(response.structuredContent, errorCode ? error : result);
      assert.deepEqual(JSON.parse(response.content[0].text), response.structuredContent);
    }
    for (const patch of [{}, { markdown: null }, { extra: "unsupported" }]) {
      const response = await client.callTool({ name: "update_career_document", arguments: { ...target, patch } });
      assert.equal(response.isError, true);
    }
    assert.equal((await fetch(`${base}/internal/next`, { headers: bridgeHeaders })).status, 204);
    const timedOut = await client.callTool({ name: "delete_career_document", arguments: target });
    assert.equal(timedOut.structuredContent.code, "timeout");
    assert.match(timedOut.structuredContent.message, /read back/);
    assert.equal((await fetch(`${base}/internal/next`, { headers: bridgeHeaders })).status, 204);
    assert.ok(!startupOutput.includes("Private-P29-fixture"));
  }
  await verifySafariLocator();
  console.log("MCP registration and mock bridge tests passed");
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
}).finally(async () => {
  try { await client?.close(); } catch (_) { }
  if (child && !child.killed) {
    child.kill("SIGTERM");
    await Promise.race([new Promise((resolve) => child.once("exit", resolve)), sleep(1_000)]);
  }
});
