#!/usr/bin/env bash
# vendor.sh: checks cert-manager's pins against upstream: the chart version's digest in charts.jetstack.io's index
# equals CHART_DIGEST, and each image digest in the HelmRelease is what quay.io serves for the chart's tag today.
# Needs curl. Run on platform-ci for a change to this component. An upgrade changes a pin here and in
# pcb-design-kit's deploy/images/pins.env together.
set -euo pipefail
VERSION=v1.21.3
CHART_DIGEST=9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
CHART_INDEX=https://charts.jetstack.io/index.yaml

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
rel="$here/src/release/helmrelease.yaml"
fail=0
bad() { echo "✖ $*" >&2; fail=1; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

grep -q "version: \"$VERSION\"" "$rel" || bad "helmrelease.yaml doesn't ask for chart $VERSION"
curl -fsSL --retry 3 -o "$tmp/index.yaml" "$CHART_INDEX"
digest="$(awk -v want="$VERSION" '
  /^  [A-Za-z0-9-]+:$/ { name = $1 }
  /^  - / { if (name == "cert-manager:" && v == want && d != "") print d; v = ""; d = "" }
  /^    digest: / { d = $2 }
  /^    version: / { v = $2 }
  END { if (name == "cert-manager:" && v == want && d != "") print d }' "$tmp/index.yaml" | head -n 1)"
[ "$digest" = "$CHART_DIGEST" ] && echo "✔ chart cert-manager $VERSION digest $digest" ||
  bad "chart cert-manager $VERSION: the index says '${digest:-nothing}', the pin says $CHART_DIGEST"

ACCEPT='Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
# repository: quay.io/<repo> followed by digest: sha256:<d>, for each part.
while read -r repo; do
  want="$(grep -A1 -E "^ +repository: $repo\$" "$rel" | sed -n 's/^ *digest: //p')"
  got="$(curl -fsSI -H "$ACCEPT" "https://quay.io/v2/${repo#quay.io/}/manifests/$VERSION" | tr -d '\r' |
    awk -F': ' 'tolower($1) == "docker-content-digest" { print $2 }')"
  [ -n "$want" ] && [ "$got" = "$want" ] && echo "✔ $repo:$VERSION $want" || bad "$repo:$VERSION is '${got:-nothing}' upstream, not '${want:-unpinned}'"
done < <(sed -n 's/^ *repository: \(quay\.io\/.*\)$/\1/p' "$rel")

[ "$fail" -eq 0 ] || exit 1
echo "✔ cert-manager's pins match upstream"
