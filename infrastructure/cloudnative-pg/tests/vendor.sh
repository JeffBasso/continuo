#!/usr/bin/env bash
# vendor.sh: checks CloudNativePG's pins against upstream: each chart version's digest in
# cloudnative-pg.github.io/charts' index equals its pin, and every image digest in src/ is what ghcr.io serves for its
# tag today. Needs curl and python3. Run on platform-ci for a change to this component. An upgrade changes a pin here
# and in pcb-design-kit's deploy/images/pins.env together.
set -euo pipefail
CNPG_CHART=0.30.0
CNPG_CHART_DIGEST=993da831f6ef8dd38b8d22da88a4c21fc4d5a520c02a1ceee4cde4f593e77c3c
PLUGIN_CHART=0.9.0
PLUGIN_CHART_DIGEST=7fb78e89f25c18737e5649ae3c5e840065052f89757d541eaf310a1706ebd7dd
CHART_INDEX=https://cloudnative-pg.github.io/charts/index.yaml

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0
bad() { echo "✖ $*" >&2; fail=1; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

curl -fsSL --retry 3 -o "$tmp/index.yaml" "$CHART_INDEX"
chart_digest() {   # chart_digest <name> <version>
  awk -v name="$1:" -v want="$2" '
    /^  [A-Za-z0-9-]+:$/ { cur = $1 }
    /^  - / { if (n == name && v == want && d != "") print d; v = ""; d = ""; n = cur }
    /^    digest: / { d = $2 }
    /^    version: / { v = $2 }
    END { if (n == name && v == want && d != "") print d }' "$tmp/index.yaml" | head -n 1
}
check_chart() {    # check_chart <name> <version> <pin> <file>
  local got; got="$(chart_digest "$1" "$2")"
  grep -q "version: \"$2\"" "$4" || bad "$4 doesn't ask for chart $1 $2"
  [ "$got" = "$3" ] && echo "✔ chart $1 $2 digest $got" || bad "chart $1 $2: the index says '${got:-nothing}', the pin says $3"
}
check_chart cloudnative-pg "$CNPG_CHART" "$CNPG_CHART_DIGEST" "$here/src/release/helmrelease.yaml"
check_chart plugin-barman-cloud "$PLUGIN_CHART" "$PLUGIN_CHART_DIGEST" "$here/src/plugin/helmrelease.yaml"

ACCEPT='Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
ghcr_digest() {    # ghcr_digest <repo> <tag>
  local token
  token="$(curl -fsSL "https://ghcr.io/token?scope=repository:$1:pull" | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')"
  curl -fsSI -H "Authorization: Bearer $token" -H "$ACCEPT" "https://ghcr.io/v2/$1/manifests/$2" | tr -d '\r' |
    awk -F': ' 'tolower($1) == "docker-content-digest" { print $2 }'
}
# The operator: repository: ghcr.io/<repo> then tag: <tag>@sha256:<d>. The plugin: registry, repository, tag.
op="$here/src/release/helmrelease.yaml"
repo="$(sed -n 's/^ *repository: ghcr\.io\///p' "$op")"; ref="$(sed -n 's/^ *tag: //p' "$op")"
got="$(ghcr_digest "$repo" "${ref%@*}")"
[ "$got" = "${ref#*@}" ] && echo "✔ ghcr.io/$repo:${ref%@*} $got" || bad "ghcr.io/$repo:${ref%@*} is '$got' upstream, not ${ref#*@}"
while read -r repo; do
  ref="$(grep -A1 -E "^ +repository: $repo\$" "$here/src/plugin/helmrelease.yaml" | sed -n 's/^ *tag: //p')"
  got="$(ghcr_digest "$repo" "${ref%@*}")"
  [ "$got" = "${ref#*@}" ] && echo "✔ ghcr.io/$repo:${ref%@*} $got" || bad "ghcr.io/$repo:${ref%@*} is '$got' upstream, not ${ref#*@}"
done < <(sed -n 's/^ *repository: //p' "$here/src/plugin/helmrelease.yaml")

[ "$fail" -eq 0 ] || exit 1
echo "✔ CloudNativePG's pins match upstream"
