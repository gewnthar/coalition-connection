#!/usr/bin/env bash
# Rebuilds src/tz/data from one pinned IANA time zone release.
#
# The app carries its time zone data in the binary (the image has no files of its own), so
# the compiled zone files are committed under src/tz/data and embedded with @embedFile.
# This script is the record of how they were made: it fetches the release by tag, checks
# the commit, compiles it with the system's zic (Ubuntu 24.04's, from glibc 2.39) in slim
# form, and copies out every zone named in zone.tab plus UTC, with zones.txt listing them.
#
# CI runs it on ubuntu-24.04 and fails if any byte under src/tz/data differs from what is
# committed. To move to a newer release, change the tag and commit below, run this, and
# commit the result.
#
# Usage: tools/tz_data.sh   (from anywhere; writes src/tz/data in this checkout)
set -euo pipefail

tz_tag=2026f
tz_commit=a6cb1a1cebcc96269a02b25323c1a9424e3349a8
tz_sources=(africa antarctica asia australasia europe northamerica southamerica etcetera backward)

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
data="$repo_root/src/tz/data"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git -C "$work" init -q tz
git -C "$work/tz" fetch -q --depth 1 https://github.com/eggert/tz "refs/tags/$tz_tag"
git -C "$work/tz" checkout -q FETCH_HEAD
test "$(git -C "$work/tz" rev-parse HEAD)" = "$tz_commit"

zic --version
# zic must compile the release without a word on stderr.
(cd "$work/tz" && zic -b slim -d "$work/out" "${tz_sources[@]}") 2> "$work/zic-stderr"
if [ -s "$work/zic-stderr" ]; then
    cat "$work/zic-stderr" >&2
    exit 1
fi

# Every zone in zone.tab (one per country's region), plus UTC, in byte order.
{ grep -v '^#' "$work/tz/zone.tab" | cut -f3; echo UTC; } | LC_ALL=C sort -u > "$work/names"

rm -rf "$data"
mkdir -p "$data"
while IFS= read -r name; do
    install -D -m 0644 "$work/out/$name" "$data/$name"
done < "$work/names"

{
    echo "# IANA tz $tz_tag, commit $tz_commit, built by tools/tz_data.sh with:"
    echo "# zic -b slim ${tz_sources[*]}"
    cat "$work/names"
} > "$data/zones.txt"

echo "$(wc -l < "$work/names") zones written to src/tz/data"
