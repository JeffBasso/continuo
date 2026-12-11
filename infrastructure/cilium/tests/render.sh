#!/usr/bin/env bash
# render.sh <out>: renders Cilium's Helm chart at the pinned version with ../values.yaml into <out>, the way
# src/install.yaml was made. helm and the chart are downloaded and sha256-checked first. CI runs it twice and
# compares the two renders with each other and with src/install.yaml.
set -euo pipefail
out="${1:?usage: render.sh <out>}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELM_VERSION=v4.3.3
HELM_SHA256=6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656   # get.helm.sh's .sha256sum
CHART_VERSION=1.20.5
CHART_SHA256=0c7592eb75179ecf46dd3ec22145916f0164c4401214ea15afb5b230b1d11a21  # helm.cilium.io/index.yaml digest
KUBE_VERSION=1.37.2                                                              # deploy/images/pins.env K3S_VERSION

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
curl -fsSLo "$work/helm.tgz" "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz"
echo "${HELM_SHA256}  $work/helm.tgz" | sha256sum -c --status || { echo "✖ helm's sha256 doesn't match the pin" >&2; exit 1; }
tar -xzf "$work/helm.tgz" -C "$work" linux-amd64/helm
curl -fsSLo "$work/cilium.tgz" "https://helm.cilium.io/cilium-${CHART_VERSION}.tgz"
echo "${CHART_SHA256}  $work/cilium.tgz" | sha256sum -c --status || { echo "✖ the chart's sha256 doesn't match the pin" >&2; exit 1; }
HELM_CACHE_HOME="$work/cache" HELM_CONFIG_HOME="$work/config" HELM_DATA_HOME="$work/data" \
  "$work/linux-amd64/helm" template cilium "$work/cilium.tgz" --namespace kube-system \
  --kube-version "$KUBE_VERSION" -f "$here/../values.yaml" > "$out"
echo "✔ rendered Cilium ${CHART_VERSION} into $out ($(sha256sum "$out" | cut -c1-64))"
