const { Client } = require("@modelcontextprotocol/sdk/client/index.js");
const { StreamableHTTPClientTransport } = require("@modelcontextprotocol/sdk/client/streamableHttp.js");

async function main() {
  const client = new Client({ name: "jobpipeline-mcp-smoke-test", version: "0.1.0" });
  const port = process.env.JOBPIPELINE_MCP_PORT || "3333";
  await client.connect(new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${port}/mcp`)));
  const tools = await client.listTools();
  if (!tools.tools.some((tool) => tool.name === "ping_jobpipeline")) throw new Error("ping_jobpipeline was not discovered");
  if (!tools.tools.some((tool) => tool.name === "extract_boss_job")) throw new Error("extract_boss_job was not discovered");
  const result = await client.callTool({ name: "ping_jobpipeline", arguments: {} });
  const value = result.structuredContent;
  if (value?.status !== "ok" || value?.service !== "JobPipeline MCP") throw new Error(`Unexpected ping result: ${JSON.stringify(result)}`);
  console.log(JSON.stringify({ discovered: tools.tools.map((tool) => tool.name), ping: value }, null, 2));
  await client.close();
}
main().catch((error) => { console.error(error); process.exitCode = 1; });
