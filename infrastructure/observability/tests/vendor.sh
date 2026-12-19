#!/usr/bin/env bash
# vendor.sh: checks the stack's pins against upstream: each chart version's digest in charts.signoz.io's index, and
# each Docker Hub image digest in the HelmReleases is what Docker Hub serves for its tag today. Needs curl.
# Run on platform-ci for a change to this component. An upgrade changes a pin here, in tests/render.sh and in
# pcb-design-kit's deploy/images/pins.env together.
set -euo pipefail
SIGNOZ_CHART=1.0.2
SIGNOZ_DIGEST=094873187251d6c507cd12d9c43b44983269f8317f1162926605831194acb902
K8S_INFRA_CHART=0.18.0
K8S_INFRA_DIGEST=41beb5c191636c6de06514c7019436a31398b932bf28f5dd9457ff8872249b23
INDEX=https://charts.signoz.io/index.yaml

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0
bad() { echo "✖ $*" >&2; fail=1; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
curl -fsSL --retry 3 -o "$tmp/index.yaml" "$INDEX"
digest_of() { # chart version
  awk -v chart="$1:" -v want="$2" '
    /^  [A-Za-z0-9-]+:$/ { name = $1 }
    /^  - / { if (name == chart && v == want && d != "") print d; v = ""; d = "" }
    /^    digest: / { d = $2 }
    /^    version: / { v = $2 }
    END { if (name == chart && v == want && d != "") print d }' "$tmp/index.yaml" | head -n 1
}
for pair in "signoz $SIGNOZ_CHART $SIGNOZ_DIGEST" "k8s-infra $K8S_INFRA_CHART $K8S_INFRA_DIGEST"; do
  # shellcheck disable=SC2086
  set -- $pair
  got="$(digest_of "$1" "$2")"
  [ "$got" = "$3" ] && echo "✔ chart $1 $2 digest $got" || bad "chart $1 $2: the index says '${got:-nothing}', the pin says $3"
done
grep -q "version: \"$SIGNOZ_CHART\"" "$here/src/release/helmrelease.yaml" || bad "helmrelease.yaml doesn't ask for signoz $SIGNOZ_CHART"
for f in agent/helmrelease.yaml release/cluster-collector.yaml; do
  grep -q "version: \"$K8S_INFRA_CHART\"" "$here/src/$f" || bad "$f doesn't ask for k8s-infra $K8S_INFRA_CHART"
done

ACCEPT='Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
# repository: docker.io/<repo> then tag: "<tag>@sha256:<d>" (the signoz chart), or registry/repository/tag (k8s-infra);
# ClickHouse and Keeper: repository: docker.io/<repo>@sha256   # <tag>, then tag: "<d>" (the chart labels with the tag).
images="$(cat "$here/src/release/helmrelease.yaml" "$here/src/release/cluster-collector.yaml" "$here/src/agent/helmrelease.yaml" |
  awk '/^ *repository: / { r = $2; sub(/^docker\.io\//, "", r); v = ($3 == "#") ? $4 : "" }
       /^ *tag: "/ { t = $2; gsub(/"/, "", t)
                     if (r ~ /@sha256$/) { sub(/@sha256$/, "", r); t = v "@sha256:" t }
                     if (r != "") print r " " t; r = "" }' | sort -u)"
[ -n "$images" ] || bad "no Docker Hub images found"
while read -r repo tagged; do
  tag="${tagged%@*}"; want="${tagged#*@}"
  token="$(curl -fsS "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" |
    sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
  got="$(curl -fsSI -H "$ACCEPT" -H "Authorization: Bearer $token" "https://registry-1.docker.io/v2/${repo}/manifests/${tag}" |
    tr -d '\r' | awk -F': ' 'tolower($1) == "docker-content-digest" { print $2 }')"
  [ "$got" = "$want" ] && echo "✔ $repo:$tag $want" || bad "$repo:$tag is '${got:-nothing}' upstream, not '$want'"
done <<< "$images"

[ "$fail" -eq 0 ] || exit 1
echo "✔ the telemetry stack's pins match upstream"
