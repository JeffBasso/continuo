#!/usr/bin/env bash
# check-sums.sh [--write]: checks that every file in this component's src/ is listed in src/SHA256SUMS with its hash
# (--write writes the list instead). The release workflow runs it on the tag before anything is uploaded.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../src"
sums() { for f in *; do [ "$f" = SHA256SUMS ] || printf '%s  %s\n' "$(sha256sum "$f" | cut -c1-64)" "$f"; done; }
if [ "${1:-}" = --write ]; then
  sums > SHA256SUMS
  echo "✔ wrote src/SHA256SUMS"
  exit 0
fi
[ -f SHA256SUMS ] || { echo "✖ no SHA256SUMS in src/" >&2; exit 1; }
diff <(tr -d '\r' < SHA256SUMS) <(sums) || { echo "✖ src/ and SHA256SUMS differ (above); run check-sums.sh --write" >&2; exit 1; }
echo "✔ src/ matches SHA256SUMS"
