# JobPipeline MCP server

This Node.js server is packaged into the macOS app and listens only on
`127.0.0.1:3333`. It is normally started and stopped by JobPipeline rather than
from a terminal.

For a source build, restore this directory's dependencies before building the
Xcode project:

```sh
npm ci
```

Also place a compatible arm64 Node executable at
`Runtime/node/bin/node`. The production runtime binary is intentionally omitted
from Git because it exceeds GitHub's 100 MB file limit. See the repository
[README](../../README.md) for the source-build steps.

The server provides `ping_jobpipeline`, `extract_boss_job`,
`create_application`, `update_application`, `search_applications`,
`get_application`, and `get_jobpipeline_schema`. It never reads or writes an
arbitrary path supplied by an MCP client; project data is accessed through the
macOS app's currently open project.

See the repository [README](../../README.md) and
[MCP and Safari setup](../../docs/MCP_AND_SAFARI.md) for usage and security
boundaries.
