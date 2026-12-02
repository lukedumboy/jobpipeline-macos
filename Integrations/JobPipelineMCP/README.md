# JobPipeline MCP Server

The macOS app manages this Node.js server. Restore dependencies with `npm ci`, and supply an executable arm64 Node binary at `Runtime/node/bin/node` for Xcode source builds. See the [integration guide](../../docs/MCP_AND_SAFARI.md) for tool availability and the loopback trust model.

Run `npm test` here to exercise registration and the simulated App bridge without an active workspace.
