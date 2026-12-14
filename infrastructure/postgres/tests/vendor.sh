#!/usr/bin/env bash
# vendor.sh: checks the postgres component's image pins against upstream: every ghcr.io image in src/ (Postgres 18, by
# digest) is what ghcr.io serves for its tag today, and every python image is what Docker Hub serves. Needs curl and
# python3. Run on platform-ci for a change to this component. An upgrade changes the pin here and in pcb-design-kit's
# deploy/images/pins.env together; the operator, the plugin and their images are the cloudnative-pg component's.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0
bad() { echo "✖ $*" >&2; fail=1; }

ACCEPT='Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
token_of() { python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])'; }
digest_of() {   # digest_of <registry host> <repo> <tag> <token>
  curl -fsSI -H "Authorization: Bearer $4" -H "$ACCEPT" "https://$1/v2/$2/manifests/$3" | tr -d '\r' |
    awk -F': ' 'tolower($1) == "docker-content-digest" { print $2 }'
}
check() {       # check <image ref with tag and digest>
  local ref="$1" name tag want host repo token got
  name="${ref%%:*}"; tag="${ref#*:}"; tag="${tag%@*}"; want="${ref#*@}"
  case "$name" in
    ghcr.io/*) host=ghcr.io; repo="${name#ghcr.io/}"
               token="$(curl -fsSL "https://ghcr.io/token?scope=repository:$repo:pull" | token_of)" ;;
    *)         host=registry-1.docker.io; repo="${name#docker.io/}"; case "$repo" in */*) ;; *) repo="library/$repo" ;; esac
               token="$(curl -fsSL "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" | token_of)" ;;
  esac
  got="$(digest_of "$host" "$repo" "$tag" "$token")"
  [ "$got" = "$want" ] && echo "✔ $name:$tag $got" || bad "$name:$tag is '${got:-nothing}' upstream, not $want"
}
refs="$(grep -rhoE '(image|imageName|DRILL_IMAGE)?:? *[a-z0-9./-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}' "$here/src" |
        grep -oE '[a-z0-9./-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}' | sort -u)"
[ -n "$refs" ] || bad "no pinned images found in src/"
for ref in $refs; do check "$ref"; done
[ "$fail" -eq 0 ] || exit 1
echo "✔ the postgres component's images match upstream"
