#!/usr/bin/env bash
# image.sh <image>: runs the histogram-quantile image as ClickHouse's init container does (read-only, no capabilities,
# user 101) and checks that the program it leaves behind is SigNoz's, byte for byte, and runs.
set -euo pipefail
image="${1:?usage: image.sh <image>}"
want=fc3168f98e9f3126506d96ef8d7e6057dd777fd72786cdc58e0e8c9de80dd997
out="$(mktemp -d)"; chmod 0777 "$out"
trap 'docker run --rm -u 0 -v "$out:/out" "$image" rm -f /out/histogramQuantile; rmdir "$out"' EXIT

docker run --rm --read-only --cap-drop ALL --security-opt no-new-privileges -v "$out:/out" "$image"
got="$(sha256sum "$out/histogramQuantile" | cut -d' ' -f1)"
[ "$got" = "$want" ] || { echo "✖ the program hashes $got, not $want" >&2; exit 1; }
[ -x "$out/histogramQuantile" ] || { echo "✖ the program isn't executable" >&2; exit 1; }
"$out/histogramQuantile" < /dev/null || { echo "✖ the program doesn't run" >&2; exit 1; }
echo "✔ histogram-quantile $got, executable, and it runs"
