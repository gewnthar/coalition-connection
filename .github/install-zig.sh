#!/bin/bash
# Installs the pinned stable Zig for a CI job: ZIG_VERSION and ZIG_PUBLIC_KEY come from the
# workflow's env, and the tarball's SHA-256 and Zig's minisign signature are both checked.
# Needs minisign and jq; puts zig on the job's PATH.
set -euo pipefail
curl -fsSL --proto '=https' --retry 3 https://ziglang.org/download/index.json -o "$RUNNER_TEMP/index.json"
url=$(jq -r --arg v "$ZIG_VERSION" '.[$v]["x86_64-linux"].tarball' "$RUNNER_TEMP/index.json")
sha=$(jq -r --arg v "$ZIG_VERSION" '.[$v]["x86_64-linux"].shasum' "$RUNNER_TEMP/index.json")
if [ "$url" = "null" ] || [ "$sha" = "null" ]; then
  echo "Zig $ZIG_VERSION for x86_64-linux is not in the download index" >&2
  exit 1
fi
if [ "$url" != "https://ziglang.org/download/$ZIG_VERSION/zig-x86_64-linux-$ZIG_VERSION.tar.xz" ]; then
  echo "the index's tarball isn't Zig $ZIG_VERSION from ziglang.org: $url" >&2
  exit 1
fi
curl -fsSL --proto '=https' --retry 3 "$url" -o "$RUNNER_TEMP/zig.tar.xz"
curl -fsSL --proto '=https' --retry 3 "$url.minisig" -o "$RUNNER_TEMP/zig.tar.xz.minisig"
echo "$sha  $RUNNER_TEMP/zig.tar.xz" | sha256sum --check --strict -
# The signature must be Zig's, and its signed comment must name this very file,
# so another signed Zig tarball (an older version, say) can't stand in for it.
minisign -V -m "$RUNNER_TEMP/zig.tar.xz" -x "$RUNNER_TEMP/zig.tar.xz.minisig" \
  -P "$ZIG_PUBLIC_KEY" | tee "$RUNNER_TEMP/minisign.out"
grep -Eq "(^|[[:space:]])file:$(basename "$url" | sed 's/[.]/[.]/g')([[:space:]]|\$)" "$RUNNER_TEMP/minisign.out"
mkdir -p "$RUNNER_TEMP/zig"
tar -xJf "$RUNNER_TEMP/zig.tar.xz" -C "$RUNNER_TEMP/zig" --strip-components=1
echo "$RUNNER_TEMP/zig" >> "$GITHUB_PATH"

