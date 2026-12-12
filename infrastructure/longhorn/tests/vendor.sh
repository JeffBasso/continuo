#!/usr/bin/env bash
# vendor.sh: checks what this component copies from upstream against upstream, at the pinned versions below:
#   - src/crds: external-snapshotter's three VolumeSnapshot CRDs and its snapshot-controller (RBAC and Deployment),
#     byte for byte;
#   - src/jobs/local-path.yaml: K3s's local-path StorageClass, the same but for is-default-class "false" and its
#     comment lines;
#   - src/release/helmrelease.yaml: the chart version's digest in charts.longhorn.io's index equals CHART_DIGEST.
# vendor.sh --update writes the snapshotter files from upstream instead of checking them. Needs curl and the network.
# An upgrade changes a pin here and in pcb-design-kit's deploy/images/pins.env together.
set -euo pipefail

SNAPSHOTTER=v8.7.1
K3S=v1.37.2+k3s1
CHART_DIGEST=e57f010d2a8bcf0da5b8b03ffecf49c5bc35ddc2663588ce8f22b7567b6133ed
CHART_INDEX=https://charts.longhorn.io/index.yaml

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
update=0; [ "${1:-}" = --update ] && update=1
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail=0
get() { curl -fsSL --retry 3 --connect-timeout 20 -o "$2" "$1" || { echo "✖ download failed: $1" >&2; exit 2; }; }

snap="https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/$SNAPSHOTTER"
for f in snapshot.storage.k8s.io_volumesnapshotclasses.yaml snapshot.storage.k8s.io_volumesnapshotcontents.yaml \
         snapshot.storage.k8s.io_volumesnapshots.yaml; do
  get "$snap/client/config/crd/$f" "$tmp/$f"
done
for f in rbac-snapshot-controller.yaml setup-snapshot-controller.yaml; do
  get "$snap/deploy/kubernetes/snapshot-controller/$f" "$tmp/$f"
done
for f in "$tmp"/*.yaml; do
  n="$(basename "$f")"
  if [ "$update" = 1 ]; then cp "$f" "$here/src/crds/$n"; echo "✔ wrote src/crds/$n"; continue; fi
  if cmp -s "$f" "$here/src/crds/$n"; then echo "✔ src/crds/$n is external-snapshotter $SNAPSHOTTER's"
  else echo "✖ src/crds/$n differs from external-snapshotter $SNAPSHOTTER's" >&2; fail=1; fi
done

# K3s's StorageClass: the document of local-storage.yaml whose kind is StorageClass.
get "https://raw.githubusercontent.com/k3s-io/k3s/${K3S/+/%2B}/manifests/local-storage.yaml" "$tmp/local-storage.yaml"
awk 'BEGIN { RS = "---\n" } /\nkind: StorageClass\n|^kind: StorageClass\n/ { printf "%s", $0 }' "$tmp/local-storage.yaml" |
  sed 's/storageclass.kubernetes.io\/is-default-class: "true"/storageclass.kubernetes.io\/is-default-class: "false"/' > "$tmp/want-sc"
grep -v '^#' "$here/src/jobs/local-path.yaml" | grep -v '^ *kustomize.toolkit.fluxcd.io/' > "$tmp/have-sc"
if [ -s "$tmp/want-sc" ] && cmp -s "$tmp/want-sc" "$tmp/have-sc"; then echo "✔ src/jobs/local-path.yaml is K3s $K3S's StorageClass, not default"
else echo "✖ src/jobs/local-path.yaml differs from K3s $K3S's StorageClass with is-default-class \"false\":" >&2; diff "$tmp/want-sc" "$tmp/have-sc" >&2 || true; fail=1; fi

# The chart: the index's digest for the version the HelmRelease asks for.
version="$(sed -n 's/^ *version: *"\{0,1\}\([0-9][0-9.]*\)"\{0,1\} *$/\1/p' "$here/src/release/helmrelease.yaml" | head -n 1)"
get "$CHART_INDEX" "$tmp/index.yaml"
digest="$(awk -v want="$version" '
  /^  - / { if (v == want && d != "") print d; v = ""; d = "" }
  /^    digest: / { d = $2 }
  /^    version: / { v = $2 }
  END { if (v == want && d != "") print d }' "$tmp/index.yaml" | head -n 1)"
if [ "$digest" = "$CHART_DIGEST" ]; then echo "✔ chart longhorn $version digest $digest"
else echo "✖ chart longhorn $version: the index says '${digest:-nothing}', the pin says $CHART_DIGEST" >&2; fail=1; fi

exit "$fail"
