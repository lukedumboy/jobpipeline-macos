#!/bin/sh
set -eu

version="0.0.20"
asset="tunnel-client-runtime-v${version}-darwin-arm64.zip"
expected_sha256="8fb6a29fd777b867a3a379bf3264157debf61cb5f487c07a0dcaea1c5b6e6670"
destination="${1:-$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)}"
archive="$(mktemp -t jobpipeline-tunnel-runtime)"

cleanup() {
  rm -f "$archive"
}
trap cleanup EXIT HUP INT TERM

curl -fsSL --output "$archive" "https://github.com/openai/tunnel-client/releases/download/v${version}/${asset}"
actual_sha256="$(shasum -a 256 "$archive" | awk '{ print $1 }')"
if [ "$actual_sha256" != "$expected_sha256" ]; then
  echo "SHA-256 verification failed for ${asset}" >&2
  exit 1
fi

mkdir -p "$destination"
unzip -oq "$archive" -d "$destination"
chmod 755 "$destination/tunnel-client-runtime"
