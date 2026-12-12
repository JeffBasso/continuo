#!/usr/bin/env bash
# vendor.sh: checks what this component copies from upstream against upstream, at the pinned versions below:
#   - src/install/install.yaml: Kyverno's release install.yaml, against the release's SHA256SUMS and INSTALL_SHA256;
#   - src/install/kustomization.yaml: each image digest is what the registry serves for the release tag;
#   - src/policies/library/*.yaml: the kyverno/policies files at POLICIES, byte for byte (POLICY_DIRS says where each
#     policy lives upstream; policy-tests.sh reads upstream's test cases from the same folders at the same commit).
# vendor.sh --update writes the library files from upstream instead of checking them.
# Needs curl, tar and the network. An upgrade changes a pin here and in pcb-design-kit's deploy/images/pins.env together.
set -euo pipefail

KYVERNO=v1.20.0
INSTALL_SHA256=a93cbe980ce77142f6a5b2c0fdee72a2aaa7b1d0434116d2adbed1909dc9483e
CLI_SHA256=06b8f3ca7b5626473be8fb4d343ad54ab84e317142766f72420e7d44b80942e2
# The image digests, read by name below (DIGEST_<image, upper case>), which shellcheck can't follow.
# shellcheck disable=SC2034
DIGEST_KYVERNO=sha256:9de49c5416ea536f00a205527197ac048abdf32c5a75d633cd9afff8928f359d
# shellcheck disable=SC2034
DIGEST_KYVERNOPRE=sha256:339067e083430e0c97007541bef9cfdbac89bee13f7228772c77ae8aead14b8b
# shellcheck disable=SC2034
DIGEST_BACKGROUND_CONTROLLER=sha256:c72df38320a48fc9de10f9d23d087a117853bb08207b7f60f6d1e8457fb3ddb7
# shellcheck disable=SC2034
DIGEST_REPORTS_CONTROLLER=sha256:f54e3cc106fadb1a615d0ec11c42f741f51d3580a5f70dfbe7bd7ec58864ef03
POLICIES=39ad3cebdfcd9da4cd8129f36ae9b0f4016d5d27
POLICY_DIRS="
pod-security-vpol/baseline/disallow-capabilities
pod-security-vpol/baseline/disallow-host-namespaces
pod-security-vpol/baseline/disallow-host-path
pod-security-vpol/baseline/disallow-host-ports
pod-security-vpol/baseline/disallow-host-probes
pod-security-vpol/baseline/disallow-host-process
pod-security-vpol/baseline/disallow-privileged-containers
pod-security-vpol/baseline/disallow-proc-mount
pod-security-vpol/baseline/disallow-selinux
pod-security-vpol/baseline/restrict-apparmor-profiles
pod-security-vpol/baseline/restrict-seccomp
pod-security-vpol/baseline/restrict-sysctls
pod-security-vpol/restricted/disallow-capabilities-strict
pod-security-vpol/restricted/disallow-privilege-escalation
pod-security-vpol/restricted/require-run-as-non-root-user
pod-security-vpol/restricted/require-run-as-nonroot
pod-security-vpol/restricted/restrict-seccomp-strict
pod-security-vpol/restricted/restrict-volume-types
best-practices-vpol/disallow-latest-tag
best-practices-vpol/require-pod-requests-limits
other-vpol/require-image-checksum
"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
update=0; [ "${1:-}" = --update ] && update=1
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { echo "✔ $*"; }
bad() { echo "✖ $*" >&2; fail=1; }
get() { curl -fsSL --retry 3 --connect-timeout 20 -o "$2" "$1" || { echo "✖ download failed: $1" >&2; exit 2; }; }

# The install: the release's own SHA256SUMS line, the pin, and the vendored file agree.
get "https://github.com/kyverno/kyverno/releases/download/$KYVERNO/SHA256SUMS" "$tmp/SHA256SUMS"
rel="$(awk '$2 == "install.yaml" { print $1 }' "$tmp/SHA256SUMS")"
have="$(sha256sum "$here/src/install/install.yaml" | cut -c1-64)"
if [ "$rel" = "$INSTALL_SHA256" ] && [ "$have" = "$INSTALL_SHA256" ]; then ok "src/install/install.yaml is Kyverno $KYVERNO's"
else bad "install.yaml: the release says '${rel:-nothing}', the pin $INSTALL_SHA256, the file $have"; fi
cli="$(awk '$2 ~ /kyverno-cli_'"$KYVERNO"'_linux_x86_64.tar.gz$/ { print $1 }' "$tmp/SHA256SUMS")"
if [ "$cli" = "$CLI_SHA256" ]; then ok "the CLI pin is Kyverno $KYVERNO's linux x86_64 archive"
else bad "the CLI: the release says '${cli:-nothing}', the pin $CLI_SHA256"; fi

# The images: what the registry serves for each tag (an anonymous ghcr.io token; reg.kyverno.io fronts it).
for img in kyverno kyvernopre background-controller reports-controller; do
  var="DIGEST_$(echo "$img" | tr 'a-z-' 'A-Z_')"
  tok="$(curl -fsS "https://ghcr.io/token?service=ghcr.io&scope=repository:kyverno/$img:pull" | sed -E 's/.*"token":"([^"]+)".*/\1/')"
  got="$(curl -fsSI -H "Authorization: Bearer $tok" \
          -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
          "https://reg.kyverno.io/v2/kyverno/$img/manifests/$KYVERNO" | tr -d '\r' | awk 'tolower($1) == "docker-content-digest:" { print $2 }')"
  if [ "$got" = "${!var}" ] && grep -q "digest: ${!var}" "$here/src/install/kustomization.yaml"; then ok "image $img:$KYVERNO is ${!var}"
  else bad "image $img:$KYVERNO: the registry says '${got:-nothing}', the pin ${!var}"; fi
done

# The policies.
get "https://codeload.github.com/kyverno/policies/tar.gz/$POLICIES" "$tmp/policies.tgz"
mkdir -p "$tmp/p" && tar -xzf "$tmp/policies.tgz" -C "$tmp/p" --strip-components=1
for d in $POLICY_DIRS; do
  n="$(basename "$d")"
  if [ "$update" = 1 ]; then cp "$tmp/p/$d/$n.yaml" "$here/src/policies/library/$n.yaml"; ok "wrote $n"; continue; fi
  if cmp -s "$tmp/p/$d/$n.yaml" "$here/src/policies/library/$n.yaml"; then ok "src/policies/library/$n.yaml is kyverno/policies@${POLICIES:0:7}'s"
  else bad "src/policies/library/$n.yaml differs from kyverno/policies@${POLICIES:0:7}'s $d/$n.yaml"; fi
done

exit "$fail"
