# JobPipeline

JobPipeline is a local-first macOS job-search workspace. It stores user-owned
project data as JSONL, offers a native SwiftUI interface for applications and
events, and includes optional local MCP and Safari Web Extension integrations.

This is the `v0.1.0` public-preview source release. It is intended for people
who are comfortable building a macOS app from source.

## Highlights

- Native SwiftUI workspace for applications, events, activity, and overview.
- Application Schema v2 with separate posting, assessment, and tracking data.
- JSONL project files selected by the user; no app database is required.
- Safe JSONL writing, conflict checks, draft protection, and file-change
  watching.
- Optional local MCP server with job extraction, application creation, update,
  search, and read tools.
- Optional Safari Web Extension for user-initiated BOSS job-page capture.
- Optional Secure MCP Tunnel configuration stored locally, with its runtime key
  held in macOS Keychain.

## Requirements

- Apple Silicon Mac. The bundled Node runtime and Secure Tunnel runtime in this
  preview are `darwin-arm64` only.
- macOS 27.2 or later, and an Xcode release that includes the macOS 27.2 SDK.
- A personal Apple Developer signing team for the app and Safari extension.
- Node.js and npm for the initial source-build dependency installation and for
  supplying the development runtime described below.

Intel support, notarized builds, and a distributable installer are not part of
this preview.

## Build from source

1. Clone this repository and open `JobPipeline.xcodeproj` in Xcode.
2. In `Integrations/JobPipelineMCP`, run `npm ci` to restore the dependencies
   intentionally excluded from source control.
3. Supply an arm64 Node executable at
   `Integrations/JobPipelineMCP/Runtime/node/bin/node`. For a local development
   build, create that directory and copy the executable reported by
   `command -v node`; ensure it remains executable. The original bundled Node
   binary is intentionally not versioned because it exceeds GitHub's 100 MB
   single-file limit.
4. Select your own signing team for both targets.
5. Replace the placeholder `com.example.JobPipeline` Bundle Identifier prefix
   consistently with an identifier controlled by your team. The main app and
   extension identifiers must continue to share the same prefix.
6. Build and run the `JobPipeline` scheme for macOS.

The project contains the arm64 Secure Tunnel runtime. A Node runtime is supplied
locally for source builds as described above. Their notices and licenses are
included under `Integrations/`.

## Basic use

JobPipeline opens a user-selected project directory. A project has this shape:

```text
my-job-project/
  data/
    applications.jsonl
    events.jsonl
  schema/
    application.schema.json
    event.schema.json
```

Use the fully fictional Schema v2 fixture at
`Tests/Fixtures/ApplicationSchemaV2Project` as a starting reference. Keep real
job-search data outside a source repository.

## Optional integrations

- **MCP Server:** the app starts its local server at `127.0.0.1:3333`.
  Configure a compatible local MCP client only after the app is running.
- **Safari extension:** enable the embedded extension in Safari, authorize the
  supported BOSS domains, then use the popup to capture the currently open job
  page. The extension does not bypass logins, verification, or other site
  controls.
- **Secure Tunnel:** configuration is optional. Enter your own Tunnel ID and
  Runtime API Key in the app; the key is stored in Keychain and is not part of
  this repository. See [MCP and Safari setup](docs/MCP_AND_SAFARI.md).

## Data and privacy

- JSONL project data is your data and is not bundled with this repository.
- Do not commit `data/`, exports, diagnostic logs, `.env` files, Keychain
  exports, or Tunnel credentials.
- The repository includes only synthetic test fixtures.

## Current limitations

- Apple Silicon only.
- Source builds only; no DMG, notarization, or automatic updater.
- The 141 MB Node runtime is not stored in Git; source builders provide a
  compatible arm64 executable at the documented path.
- Secure Tunnel requires a separately obtained account, Tunnel ID, and Runtime
  API Key.
- Safari extraction is page-structure dependent and may be blocked by the
  website, login requirements, or security verification.
- This preview does not include CI or a public support SLA.

## Roadmap

- Intel and broader macOS compatibility.
- Reproducible release packaging and notarization.
- More comprehensive public documentation and automated verification.

## License

JobPipeline is available under the [MIT License](LICENSE).

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).
