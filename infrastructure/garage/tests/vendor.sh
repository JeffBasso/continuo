#!/usr/bin/env bash
# vendor.sh: checks Garage's pins against upstream. The chart's commit is the one tag GARAGE_VERSION points to and its
# Chart.yaml says that appVersion; every image digest in src/ and tests/ is what its registry serves for that tag today.
# Needs curl, jq and git. Run on platform-ci for a change to this component.
set -euo pipefail
GARAGE_VERSION=v2.6.0
CHART_COMMIT=9a4a1a2bdb0641f859f4458ff1e19f00a378e25c
REPO=https://git.deuxfleurs.fr/Deuxfleurs/garage

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0
bad() { echo "✖ $*" >&2; fail=1; }

grep -q "commit: $CHART_COMMIT" "$here/src/release/gitrepository.yaml" || bad "gitrepository.yaml doesn't pin $CHART_COMMIT"
tagged="$(git ls-remote "$REPO.git" "refs/tags/$GARAGE_VERSION^{}" | cut -f1)"
[ "$tagged" = "$CHART_COMMIT" ] || bad "tag $GARAGE_VERSION is $tagged upstream, not $CHART_COMMIT"
app="$(curl -fsSL --retry 3 "$REPO/raw/commit/$CHART_COMMIT/script/helm/garage/Chart.yaml" | sed -n 's/^appVersion: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p')"
[ "$app" = "$GARAGE_VERSION" ] || bad "the chart at $CHART_COMMIT says appVersion '$app', not $GARAGE_VERSION"

# Docker Hub: what <repo>:<tag> resolves to now.
hub_digest() {   # hub_digest <repo> <tag>
  local repo="$1" tag="$2" token
  case "$repo" in */*) ;; *) repo="library/$repo" ;; esac
  token="$(curl -fsSL "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" | jq -r .token)"
  curl -fsSI -H "Authorization: Bearer $token" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://registry-1.docker.io/v2/$repo/manifests/$tag" | tr -d '\r' | awk -F': ' 'tolower($1) == "docker-content-digest" { print $2 }'
}

check() {   # check <repo> <tag> <digest>
  local got
  got="$(hub_digest "$1" "$2")"
  if [ "$got" = "$3" ]; then echo "✔ $1:$2 $3"; else bad "$1:$2 is $got upstream, not $3"; fi
}

# repository: x / tag: <tag>@sha256:<d> pairs (the HelmRelease), and image: <repo>:<tag>@sha256:<d> lines.
while read -r repo; do
  tagline="$(grep -A1 -E "^ +repository: $repo\$" "$here/src/release/helmrelease.yaml" | sed -n 's/^ *tag: //p')"
  check "$repo" "${tagline%@*}" "${tagline#*@}"
done < <(sed -n 's/^ *repository: //p' "$here/src/release/helmrelease.yaml")
while read -r ref; do
  name="${ref%@*}"
  check "${name%:*}" "${name##*:}" "${ref#*@}"
done < <(grep -rhoE 'image: [a-z0-9./_-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}' "$here/src" "$here/tests" | sed 's/^image: //' | sort -u)

[ "$fail" -eq 0 ] || exit 1
echo "✔ Garage's pins match upstream"
