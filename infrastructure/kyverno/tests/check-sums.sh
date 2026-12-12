#!/usr/bin/env bash
# check-sums.sh: checks that every file under this component's src/ (its three folders) is listed in src/SHA256SUMS
# with its hash, and that SHA256SUMS lists nothing else. The release workflow runs it on the tag before anything is
# uploaded; anyone can run it on a checkout. --write rewrites SHA256SUMS from the files instead.
set -euo pipefail
src="$(cd "$(dirname "${BASH_SOURCE[0]}")/../src" && pwd)"
cd "$src"
files="$(find . -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort)"
if [ "${1:-}" = --write ]; then
  # shellcheck disable=SC2086
  sha256sum $files | sed 's/ \*/  /' > SHA256SUMS
  echo "✔ wrote src/SHA256SUMS ($(wc -l < SHA256SUMS) files)"
  exit 0
fi
[ -f SHA256SUMS ] || { echo "✖ no SHA256SUMS in src/" >&2; exit 1; }
n=0
for f in $files; do
  want="$(grep -E "^[0-9a-fA-F]{64} [ *]$f\$" SHA256SUMS | cut -c1-64 | tr 'A-F' 'a-f' || true)"
  got="$(sha256sum "$f" | cut -c1-64)"
  [ "$want" = "$got" ] || { echo "✖ $f hashes $got, but SHA256SUMS says '${want:-nothing}'" >&2; exit 1; }
  echo "✔ $f $got"
  n=$((n+1))
done
[ "$n" -gt 0 ] || { echo "✖ src/ holds nothing but SHA256SUMS" >&2; exit 1; }
listed="$(wc -l < SHA256SUMS | tr -d ' ')"
[ "$listed" = "$n" ] || { echo "✖ SHA256SUMS lists $listed files, src/ holds $n" >&2; exit 1; }
