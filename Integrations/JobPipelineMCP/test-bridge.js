const { Client } = require("@modelcontextprotocol/sdk/client/index.js");
const { StreamableHTTPClientTransport } = require("@modelcontextprotocol/sdk/client/streamableHttp.js");

async function main() {
  const port = process.env.JOBPIPELINE_MCP_PORT || "3333";
  const base = `http://127.0.0.1:${port}`;
  const client = new Client({ name: "jobpipeline-bridge-test", version: "0.1.0" });
  await client.connect(new StreamableHTTPClientTransport(new URL(`${base}/mcp`)));
  const call = client.callTool({ name: "extract_boss_job", arguments: { url: "https://www.zhipin.com/mpa/html/weijd/weijd-job/test" } });
  let next;
  for (let attempt = 0; attempt < 20; attempt += 1) {
    next = await fetch(`${base}/internal/next`);
    if (next.status === 200) break;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  if (!next || !next.ok) throw new Error(`No queued request: HTTP ${next?.status}`);
  const request = await next.json();
  const callback = await fetch(`${base}/internal/result`, { method: "POST", headers: { "content-type": "application/json", Origin: "safari-web-extension://014D20EF-D450-469E-B2E8-121C05375F78" }, body: JSON.stringify({ requestId: request.requestId, ok: true, job: { status: "success", position: "Bridge test" } }) });
  if (callback.status !== 202) throw new Error(`Callback rejected: HTTP ${callback.status}`);
  const result = await call;
  if (result.structuredContent?.position !== "Bridge test") throw new Error(`Unexpected bridge result: ${JSON.stringify(result)}`);
  console.log(JSON.stringify({ requestId: request.requestId, result: result.structuredContent }, null, 2));
  await client.close();
}
main().catch((error) => { console.error(error); process.exitCode = 1; });
