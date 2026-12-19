#!/usr/bin/env bash
# validate-collectors.sh <render>: the node agent and the cluster collector, checked by their own pinned image:
# `validate` reads each rendered config and builds every component in it, so a key or a statement the collector
# refuses fails here and not on the cluster. <render> is tests/render.sh's output. The containers get no network;
# what a pod would have (its service account, its environment) is a throwaway stand-in.
# SigNoz's own collector isn't here: its image has no validate command.
# Needs docker, openssl and a python with PyYAML (PYTHON, default python).
set -euo pipefail
render="${1:?usage: validate-collectors.sh <render>}"
PYTHON="${PYTHON:-python}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/sa"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=stand-in -keyout "$work/key.pem" -out "$work/sa/ca.crt" 2> /dev/null
echo stand-in > "$work/sa/token"
echo stand-in > "$work/sa/namespace"

for name in agent cluster; do
  mkdir -p "$work/$name"
  # The workload's image, its config file, and its environment (a field or Secret reference gets a stand-in).
  "$PYTHON" -I - "$render/$name.yaml" "$work/$name" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")) if d]
(pod,) = [d["spec"]["template"]["spec"] for d in docs if d["kind"] in ("DaemonSet", "Deployment")]
(c,) = pod["containers"]
(config,) = [x for d in docs if d["kind"] == "ConfigMap" for k, x in d["data"].items() if k.endswith("-config.yaml")]
out = sys.argv[2]
env = {e["name"]: "127.0.0.1" if e["name"].endswith("_IP") else "stand-in" if "valueFrom" in e else str(e.get("value", ""))
       for e in c.get("env", [])}
env.update(KUBERNETES_SERVICE_HOST="127.0.0.1", KUBERNETES_SERVICE_PORT="443")
open(out + "/image", "w").write(c["image"])
open(out + "/config.yaml", "w", encoding="utf-8").write(config)
open(out + "/env", "w", encoding="utf-8").write("".join(f"{k}={x}\n" for k, x in env.items()))
PY
  chmod -R a+rX "$work"
  docker run --rm --network none --read-only --env-file "$work/$name/env" \
    -v "$work/$name/config.yaml:/conf/config.yaml:ro" -v "$work/sa:/var/run/secrets/kubernetes.io/serviceaccount:ro" \
    "$(cat "$work/$name/image")" validate --config=/conf/config.yaml \
    || { echo "✖ $name: the collector refuses its config" >&2; exit 1; }
  echo "✔ $name: the collector accepts its config"
done
