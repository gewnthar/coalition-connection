#!/bin/sh
# Checks ESI's published spec against what the app needs of it (tools/esi_spec_check.zig):
# every route of src/esi/route.zig is in it with its method, takes the scope the app asks
# for it, and answers with every field its parser requires. Then prints the spec's own text
# for the routes the app means to read next. Run from the repository's root, with zig on the
# PATH and the network open to esi.evetech.net, by .github/workflows/static-data.yml.
#
# usage: tools/esi_spec_check.sh <work directory, made if missing>
#
# The spec is asked for at the compatibility date every request of the app sends
# (src/constants.zig): without one ESI answers as it did in 2020.
set -eu

if [ "$#" -ne 1 ]; then
    echo "usage: tools/esi_spec_check.sh <work directory>" >&2
    exit 2
fi
mkdir -p "$1"
work=$(cd "$1" && pwd)

date=$(sed -n 's/^pub const esi_compatibility_date = "\([0-9-]*\)";$/\1/p' src/constants.zig)
if [ -z "$date" ]; then
    echo "FAILED: src/constants.zig names no esi_compatibility_date" >&2
    exit 1
fi
echo "ESI's spec at compatibility date $date"
curl -fsS --retry 3 --max-time 60 -H "X-Compatibility-Date: $date" \
    -o "$work/openapi.json" "https://esi.evetech.net/meta/openapi.json?compatibility_date=$date"
zig build esi-spec --release=safe -- "$work/openapi.json"
