#!/usr/bin/env bash
# images.sh <command>: the container images this repo builds itself. .github/workflows/images.yml runs it on main; the
# maintainers' own CI builds and tests every image with it before a change gets here.
#
#   list               the images' names
#   build <name>       builds it as <name>:local
#   test <name>        runs its component's own tests/image.sh against <name>:local
#   push <name> <sha>  pushes it to $REGISTRY/<name>:<sha>, then reads it back with no sign-in, as a cluster would,
#                      and prints <image>@<digest>: what a manifest pins. Sign in to the registry first.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
REGISTRY="${REGISTRY:-ghcr.io/jeffbasso/continuo}"

die() { echo "✖ $*" >&2; exit 1; }

# name: the folder its Dockerfile is in, and its test.
image() {
  case "$1" in
    hello)              folder=apps/hello/app; test=apps/hello/tests/image.sh ;;
    telemetry-mcp)      folder=apps/telemetry-mcp/app; test=apps/telemetry-mcp/tests/image.sh ;;
    histogram-quantile) folder=infrastructure/observability/images/histogram-quantile
                        test=infrastructure/observability/tests/image.sh ;;
    *) die "no image '$1'" ;;
  esac
}

# name digest: can someone with no account read it? A new package on GHCR can start out private.
public() {
  local path="${REGISTRY#ghcr.io/}/$1" token
  token="$(curl -fsS "https://ghcr.io/token?service=ghcr.io&scope=repository:$path:pull" | jq -r .token)" || return 1
  curl -fsS -o /dev/null -H "Authorization: Bearer $token" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://ghcr.io/v2/$path/manifests/$2"
}

cmd="${1:-}"
case "$cmd" in
  list) printf '%s\n' hello telemetry-mcp histogram-quantile ;;
  build)
    image "${2:?name}"
    DOCKER_BUILDKIT=1 docker build --platform linux/amd64 -t "$2:local" "$folder" ;;
  test)
    image "${2:?name}"
    bash "$test" "$2:local" ;;
  push)
    image "${2:?name}"
    [[ "${3:-}" =~ ^[0-9a-f]{40}$ ]] || die "push needs the commit's full sha, not '${3:-}'"
    docker tag "$2:local" "$REGISTRY/$2:$3"
    docker push -q "$REGISTRY/$2:$3" > /dev/null
    digest="$(docker inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$REGISTRY/$2:$3" \
                | sed -n "s|^$REGISTRY/$2@||p" | head -n 1)"
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "pushed $2, but got no digest for it"
    echo "$REGISTRY/$2@$digest"
    [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "Image: $REGISTRY/$2@$digest" >> "$GITHUB_STEP_SUMMARY"
    public "$2" "$digest" || die "$2 is pushed, but nobody can pull it without signing in. Make the package public once:" \
      "its page on GitHub, Package settings, Change visibility. Then run this workflow again." ;;
  *) die "usage: images.sh list | build <name> | test <name> | push <name> <sha>" ;;
esac
