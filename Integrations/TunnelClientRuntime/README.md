# OpenAI tunnel-client runtime

This directory contains the macOS arm64 customer runtime from the official
`openai/tunnel-client` release.

- Version: `v0.0.20`
- Archive: `tunnel-client-runtime-v0.0.20-darwin-arm64.zip`
- SHA-256: `8fb6a29fd777b867a3a379bf3264157debf61cb5f487c07a0dcaea1c5b6e6670`
- Source: `https://github.com/openai/tunnel-client/releases/tag/v0.0.20`

`LICENSE`, `NOTICE`, the bundled license inventory, and the SPDX SBOM are
preserved from the release archive. The runtime is launched only from the app
bundle and receives each user's runtime API key through a process-only
environment variable; no credentials are included in this directory.
