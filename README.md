# JobPipeline

JobPipeline is a local-first, AI-integrated job search workspace for macOS. It brings captured jobs, applications, follow-ups, career information, and AI-assisted work into one user-owned workspace. This is the **v0.2.0 source-only Public Preview**. See the [release notes](docs/RELEASE_NOTES.md).

![JobPipeline Overview dashboard with application totals and a daily progress chart](docs/assets/screenshots/overview.png)

Screenshots show the actual application interface, with personal information and sensitive operational data anonymized for public presentation.

## Core features

- Create, open, close, and restore SQLite workspaces, with a welcome window and recent projects.
- Review captured jobs in Job Inbox and track applications and events. Inbox records and applications can refer to the same underlying job posting.
- Keep structured experience, education, skills, and languages in Career Profile. Review matching, scoring, auto-triage, and communication preferences in Job Search Strategy.
- Create, edit, import, export, and copy multiple Markdown career documents. The editor preserves source text and uses explicit saves.
- Connect a trusted local MCP client for project queries and controlled writes. The embedded native Safari extension captures the current supported BOSS job page and saves it to Inbox.
- Use the main app and native Safari extension in English or Simplified Chinese. iPhone Mirroring capture and OCR are available as a preview.

| Applications | Career Profile |
| --- | --- |
| ![Applications table with dates, companies, and roles](docs/assets/screenshots/applications.png) | ![Career Profile summary and career document list](docs/assets/screenshots/career-profile.png) |
| **Job Search Strategy** | **MCP Server** |
| ![Job Search Strategy with targets, constraints, and preferences](docs/assets/screenshots/job-search-strategy.png) | ![MCP Server status and recent tool requests](docs/assets/screenshots/mcp-server.png) |

[View all screenshots](docs/SCREENSHOTS.md)

## Architecture

```mermaid
flowchart LR
    UI[SwiftUI workspace] --> Store[ProjectStore and workspace lifecycle]
    Client[Trusted local MCP client] --> MCP[Node.js MCP server]
    MCP --> Bridge[Swift App bridge]
    Bridge --> Store
    Safari[Native Safari App Extension] --> IPC[Native App Group IPC]
    IPC --> Store
    Store --> GRDB[GRDB repositories]
    GRDB --> DB[(Workspace SQLite)]
```

SQLite is the daily data store. The workspace directory contains `data/jobpipeline.sqlite` and `data/storage.json`. Migrations v1–v6 cover workspace data, Career Context, Unified Posting, percentage scoring and career documents. JSONL remains supported by historical migration tooling and synthetic fixtures.

Writes are subject to repository validation, transactions where applicable, project identity checks and Revision checks on supported mutations. Editing views protect unsaved drafts. MCP writes should follow the user's explicit instructions. The app’s internal Bridge token does not authenticate external HTTP clients. Keep workspace files, exports, raw captures and logs private. See [MCP and Safari setup](docs/MCP_AND_SAFARI.md).

## Build from source

1. Use an Apple Silicon Mac with macOS 27.2 or later and Xcode with the macOS 27.2 SDK. Open `JobPipeline.xcodeproj` and allow SwiftPM to resolve the committed GRDB 7.12.0 pin.
2. Install a compatible arm64 Node.js and npm (Node 26 was used for validation). From the repository root, run:

   ```sh
   (cd Integrations/JobPipelineMCP && npm ci)
   mkdir -p Integrations/JobPipelineMCP/Runtime/node/bin
   install -m 755 "$(command -v node)" Integrations/JobPipelineMCP/Runtime/node/bin/node
   ```

   Both restored npm dependencies and the supplied runtime are ignored by Git; Xcode copies them from the integration directory into the app bundle.
3. In Xcode select a developer team for the app and native extension. Replace the `com.example.JobPipeline` prefix consistently in Target identifiers and bundle lookups. Register an App Group for that team and set the exact same group in both targets’ entitlements and `Shared/NativeJobInboxIPC.swift`. If your team uses a different group naming format, replace the whole App Group value. Use a team and provisioning configuration that support the required App Group entitlement.
4. Run the `JobPipeline` macOS scheme. In Welcome Window choose **Create a New Project** and select a new or empty folder. The app initializes the SQLite workspace.

For local regression checks, run `Tools/run-regression.sh targeted SQLiteMigrationFixtureTest CareerContextFixtureTest NativeJobInboxIPCCompatibilityTest mcp`. Tests use synthetic data. See [examples](examples/README.md) for fixture details.

## Current limitations

- Source only. No signed, notarized installer or Intel runtime is provided.
- Markdown editing is plain text. Preview, rendering and PDF export are outside this release.
- Career document create replay is limited to the current App process. After a timeout or restart, read back before retrying.
- Some registered MCP tools are placeholders or require the legacy Web Extension, which is outside the default app bundle.
- iPhone Capture requires appropriate macOS permissions and a working iPhone Mirroring connection. Secure Tunnel is optional and requires your own provider configuration.
- Auto-Triage stores policy and guides MCP-assisted workflows. It does not include a background automatic scoring engine. FTS and RAG are experimental.

JobPipeline is available under the [MIT License](LICENSE). Bundled third-party notices and licenses are under [Integrations](Integrations/). See [CONTRIBUTING](CONTRIBUTING.md) and [SECURITY](SECURITY.md).
