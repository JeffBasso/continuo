#!/usr/bin/env bash
# check-sums.sh: checks that every file in this component's src/ is listed in src/SHA256SUMS with its hash.
# The release workflow runs it on the tag before anything is uploaded; anyone can run it on a checkout.
set -euo pipefail
src="$(cd "$(dirname "${BASH_SOURCE[0]}")/../src" && pwd)"
cd "$src"
[ -f SHA256SUMS ] || { echo "✖ no SHA256SUMS in src/" >&2; exit 1; }
n=0
for f in *; do
  [ -f "$f" ] && [ "$f" != SHA256SUMS ] || continue
  want="$(grep -E "^[0-9a-fA-F]{64} [ *]$f\$" SHA256SUMS | cut -c1-64 | tr 'A-F' 'a-f' || true)"
  got="$(sha256sum "$f" | cut -c1-64)"
  [ "$want" = "$got" ] || { echo "✖ $f hashes $got, but SHA256SUMS says '${want:-nothing}'" >&2; exit 1; }
  echo "✔ $f $got"
  n=$((n+1))
done
[ "$n" -gt 0 ] || { echo "✖ src/ holds nothing but SHA256SUMS" >&2; exit 1; }
