# MCP and Safari setup

## Local MCP

The app starts its managed Node.js service at `http://127.0.0.1:3333/mcp` when the required runtime is supplied. Use a trusted local MCP client. The MCP Server page shows service status. Open a workspace and use `ping_jobpipeline` or a read tool to identify the active project.

The current build supports application and Inbox queries, controlled application and event changes, Inbox conversion, Career Context reads and updates, and five career document tools. Career documents are independent of Candidate Profile. Listing returns metadata only; details and explicit writes carry the original Markdown. Updates and deletes use the caller's expected Revision. Create replay is limited to a single App process. After a timeout or restart, read back before retrying.

The HTTP endpoint binds to loopback. The Bridge token authenticates internal traffic between the App and Node. It does not authenticate MCP clients. Project ID, Revision and policy approval fields are business constraints, not independent verification of the person or their intent. Do not expose the HTTP endpoint directly to the internet. Keep diagnostics and private job or career content local.

## Safari

Build and sign the app and its **Native Safari App Extension** with a matching App Group. Enable JobPipeline in Safari Settings and authorize only the pages you want to use. Open a supported BOSS job page and use the toolbar popover to inspect or save the job to Inbox, copy job details, or export RAW DOM. From the macOS workspace, the native locator can find an already-open job tab. The extension does not automate login, security verification, applications or recruiter messages.

The **Legacy Safari Web Extension** remains in source for shared parser assets and historical tooling. The default app embeds only the native extension. The MCP `extract_boss_job` and `locate_safari_job_tab` tools and Safari Probe diagnostic still depend on the legacy Web Extension and are unavailable in that default configuration.

`append_career_event`, `start_iphone_page_capture` and `get_iphone_capture_result` are registered placeholders. The synchronous iPhone capture tools require a working iPhone Mirroring session and permissions. Career document transport has automated UTF-8 fidelity coverage. The patched transport has not yet been revalidated through a live ChatGPT client.

## Secure Tunnel

Secure Tunnel is an optional preview. Use your own provider account, Tunnel ID and runtime key. The app stores the key in macOS Keychain and the configuration locally. The bundled arm64 runtime and its notices are in [TunnelClientRuntime](../Integrations/TunnelClientRuntime/). Verify your provider's access controls before connecting a remote client, since it can reach a service with workspace read and write capabilities.
