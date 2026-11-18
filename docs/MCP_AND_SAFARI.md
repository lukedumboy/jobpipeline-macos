# MCP and Safari setup

These integrations are optional. The macOS app remains usable when neither is
configured.

## Local MCP server

When JobPipeline launches, it starts the bundled MCP server on
`127.0.0.1:3333`. The service is local-only. The app manages its lifetime and
shows status and logs in the **MCP Server** workspace.

Available tools include read-only job extraction and project queries, plus
explicit application creation and update operations. Write tools act only on
the project currently open in the macOS app and use the app's normal validation
and JSONL writing path.

Never expose this loopback service directly to the public internet.

## Safari Web Extension

1. Build and run JobPipeline from Xcode using your signing team.
2. In Safari Settings, enable the JobPipeline extension.
3. Grant the extension access only to supported BOSS domains when prompted.
4. Open a job page and use the extension popup to inspect or copy data.

JobPipeline reads pages only after a user action. It does not automate login,
CAPTCHA, security verification, application submission, or recruiter messages.

## Secure MCP Tunnel

Secure Tunnel is optional. To configure it, use the **Secure Tunnel** workspace
in the app and provide your own Tunnel ID and Runtime API Key. The ID is stored
in the app's Application Support directory; the API key is stored in the
current user's macOS Keychain.

No Tunnel ID, API key, Keychain export, or user configuration belongs in this
repository. Follow the current OpenAI documentation for account eligibility
and tunnel provisioning.
