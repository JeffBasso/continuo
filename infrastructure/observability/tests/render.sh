#!/usr/bin/env bash
# render.sh <out>: renders the stack's two charts the way Flux installs them, into <out>/signoz.yaml,
# <out>/agent.yaml and <out>/cluster.yaml: each HelmRelease's values with Flux's ${VAR:=default} filled in, the
# signoz release with the generated collector values first. helm and both charts are downloaded and sha256-checked
# first. The post-renderer patches are not applied here: the kit's tests apply them to the render.
# Needs curl and a python with PyYAML (PYTHON, default python: CI runs it under uv run).
set -euo pipefail
out="${1:?usage: render.sh <out>}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHON="${PYTHON:-python}"
HELM_VERSION=v4.3.3
HELM_SHA256=6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656   # get.helm.sh's .sha256sum
SIGNOZ_CHART=1.0.2
SIGNOZ_SHA256=094873187251d6c507cd12d9c43b44983269f8317f1162926605831194acb902  # charts.signoz.io/index.yaml digest
K8S_INFRA_CHART=0.18.0
K8S_INFRA_SHA256=41beb5c191636c6de06514c7019436a31398b932bf28f5dd9457ff8872249b23
KUBE_VERSION=1.37.2                                                              # deploy/images/pins.env K3S_VERSION

mkdir -p "$out"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fetch() { # url sha256 file
  curl -fsSLo "$3" "$1"
  echo "$2  $3" | sha256sum -c --status || { echo "✖ $1: its sha256 doesn't match the pin" >&2; exit 1; }
}
fetch "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz" "$HELM_SHA256" "$work/helm.tgz"
tar -xzf "$work/helm.tgz" -C "$work" linux-amd64/helm
fetch "https://github.com/SigNoz/charts/releases/download/signoz-${SIGNOZ_CHART}/signoz-${SIGNOZ_CHART}.tgz" \
  "$SIGNOZ_SHA256" "$work/signoz.tgz"
fetch "https://github.com/SigNoz/charts/releases/download/k8s-infra-${K8S_INFRA_CHART}/k8s-infra-${K8S_INFRA_CHART}.tgz" \
  "$K8S_INFRA_SHA256" "$work/k8s-infra.tgz"

# values <helmrelease.yaml> <out.yaml>: the HelmRelease's values, Flux's ${VAR:=default} replaced by the default.
values() {
  "$PYTHON" -I - "$1" "$2" <<'PY'
import re, sys, yaml
text = re.sub(r"\$\{[A-Za-z_][A-Za-z0-9_]*:=([^}]*)\}", lambda m: m.group(1), open(sys.argv[1], encoding="utf-8").read())
doc = next(d for d in yaml.safe_load_all(text) if d and d.get("kind") == "HelmRelease")
yaml.safe_dump(doc["spec"]["values"], open(sys.argv[2], "w", encoding="utf-8"), sort_keys=False)
PY
}
"$PYTHON" -I -c 'import sys, yaml; cm = yaml.safe_load(open(sys.argv[1], encoding="utf-8")); open(sys.argv[2], "w", encoding="utf-8").write(cm["data"]["values.yaml"])' \
  "$here/src/release/collector-values.yaml" "$work/collector.yaml"
values "$here/src/release/helmrelease.yaml" "$work/signoz-values.yaml"
values "$here/src/agent/helmrelease.yaml" "$work/agent-values.yaml"
values "$here/src/release/cluster-collector.yaml" "$work/cluster-values.yaml"

helm() {
  HELM_CACHE_HOME="$work/cache" HELM_CONFIG_HOME="$work/config" HELM_DATA_HOME="$work/data" \
    "$work/linux-amd64/helm" template "$@" --kube-version "$KUBE_VERSION" --include-crds=false
}
helm signoz "$work/signoz.tgz" --namespace observability -f "$work/collector.yaml" -f "$work/signoz-values.yaml" \
  > "$out/signoz.yaml"
helm k8s-infra-agent "$work/k8s-infra.tgz" --namespace observability-agent -f "$work/agent-values.yaml" > "$out/agent.yaml"
helm k8s-infra-cluster "$work/k8s-infra.tgz" --namespace observability -f "$work/cluster-values.yaml" > "$out/cluster.yaml"
echo "✔ rendered signoz ${SIGNOZ_CHART} and k8s-infra ${K8S_INFRA_CHART} into $out"
