"""The Secrets Garage needs, for a cluster with no private repo (the standalone entry, CI, a throwaway):

  garage/garage-secrets          rpcSecret (64 hex), adminToken, metricsToken
  garage/garage-keys             <key>-id (GK + 24 hex) and <key>-secret (64 hex) for every key in KEYS
  longhorn-system/longhorn-garage  longhorn-writer's key and the garage-s3 endpoint, for Longhorn's backup target

--apply (the garage-keys Job): creates each one that is missing, through the API with the Job's service account,
and never changes one that exists. longhorn-garage always carries the longhorn-writer key garage-keys really holds.
--print: the three as YAML on stdout, fresh values, for a private repo's SOPS files (pipe it to sops, never to disk).
Standard library only.
"""
import argparse
import base64
import json
import os
import secrets
import ssl
import sys
import urllib.error
import urllib.request
from pathlib import Path

S3_ENDPOINT = "http://garage-s3.garage.svc.cluster.local:3900"
SA = Path("/var/run/secrets/kubernetes.io/serviceaccount")
# The setup's plan.json keys, in its order (a test keeps the two the same).
KEYS = ["postgres-writer", "longhorn-writer", "chainsaw", "backup-reader", "backup-status-writer", "drill-writer",
        "backup-status-reader", "drill-reader"]


def _secret(ns: str, name: str, data: dict) -> dict:
    return {"apiVersion": "v1", "kind": "Secret", "metadata": {"name": name, "namespace": ns}, "type": "Opaque",
            "stringData": data}


def _longhorn(kid: str, secret: str) -> dict:
    return _secret("longhorn-system", "longhorn-garage",
                   {"AWS_ACCESS_KEY_ID": kid, "AWS_SECRET_ACCESS_KEY": secret, "AWS_ENDPOINTS": S3_ENDPOINT})


def make_secrets(keys: list[str]) -> list[dict]:
    """Fresh values for the three Secrets, in the order they are applied."""
    core = {"rpcSecret": secrets.token_hex(32), "adminToken": secrets.token_urlsafe(32),
            "metricsToken": secrets.token_urlsafe(32)}
    kv = {}
    for k in keys:
        kv[f"{k}-id"] = "GK" + secrets.token_hex(12)
        kv[f"{k}-secret"] = secrets.token_hex(32)
    return [_secret("garage", "garage-secrets", core), _secret("garage", "garage-keys", kv),
            _longhorn(kv["longhorn-writer-id"], kv["longhorn-writer-secret"])]


def _request(url: str, token: str, ctx, method: str, body: dict | None = None):
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None,
                                 headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, context=ctx, timeout=30) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, {}


def apply(api: str, token: str, ctx, wanted: list[dict]) -> list[str]:
    """Creates each missing Secret; returns one line per Secret."""
    out, kept_keys = [], None   # kept_keys: garage-keys as the cluster already holds it
    for s in wanted:
        ns, name = s["metadata"]["namespace"], s["metadata"]["name"]
        if name == "longhorn-garage" and kept_keys is not None:
            s = _longhorn(kept_keys["longhorn-writer-id"], kept_keys["longhorn-writer-secret"])
        code, _ = _request(f"{api}/api/v1/namespaces/{ns}/secrets", token, ctx, "POST", s)
        if code == 201:
            out.append(f"{ns}/{name}: created")
        elif code == 409:
            out.append(f"{ns}/{name}: already there, left as it is")
        else:
            raise RuntimeError(f"{ns}/{name}: the API answered HTTP {code}")
        if name == "garage-keys" and code == 409:
            code, got = _request(f"{api}/api/v1/namespaces/{ns}/secrets/{name}", token, ctx, "GET")
            if code != 200:
                raise RuntimeError(f"{ns}/{name}: can't read it (HTTP {code})")
            kept_keys = {k: base64.b64decode(v).decode() for k, v in got.get("data", {}).items()}
            if "longhorn-writer-id" not in kept_keys or "longhorn-writer-secret" not in kept_keys:
                raise RuntimeError(f"{ns}/{name} holds no longhorn-writer key")
    return out


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--apply", action="store_true")
    g.add_argument("--print", action="store_true")
    a = p.parse_args(argv)
    wanted = make_secrets(KEYS)
    if a.print:
        for s in wanted:
            print("---")
            print(json.dumps(s, indent=2))
        return 0
    host, port = os.environ["KUBERNETES_SERVICE_HOST"], os.environ.get("KUBERNETES_SERVICE_PORT", "443")
    ctx = ssl.create_default_context(cafile=str(SA / "ca.crt"))
    try:
        for line in apply(f"https://{host}:{port}", (SA / "token").read_text().strip(), ctx, wanted):
            print(line, flush=True)
    except RuntimeError as e:
        print(f"garage-keys: failed: {e}", file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
