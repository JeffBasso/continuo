"""The Secrets Garage needs, for a cluster with no private repo (the standalone entry, CI, a throwaway):

  garage/garage-secrets          rpcSecret (64 hex), adminToken, metricsToken
  garage/garage-keys             <key>-id (GK + 24 hex) and <key>-secret (64 hex) for every key in KEYS
  longhorn-system/longhorn-garage  longhorn-writer's key and the garage-s3 endpoint, for Longhorn's backup target
  postgres/postgres-s3           postgres-writer's key, for Postgres's WAL archive and base backups
  postgres-drill/postgres-drill-s3  postgres-drill-reader's and postgres-drill-status's keys, for the restore drill

--apply (the garage-keys Job): creates each one that is missing, through the API with the Job's service account,
and never changes one that exists. The last three always carry the keys garage-keys really holds.
--print: the five as YAML on stdout, fresh values, for a private repo's SOPS files (pipe it to sops, never to disk).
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
S3_REGION = "garage"   # Garage's s3_region: a signed request naming another region is refused
SA = Path("/var/run/secrets/kubernetes.io/serviceaccount")
# The setup's plan.json keys, in its order (a test keeps the two the same).
KEYS = ["postgres-writer", "longhorn-writer", "chainsaw", "backup-reader", "backup-status-writer", "drill-writer",
        "backup-status-reader", "drill-reader", "postgres-drill-reader", "postgres-drill-status"]


def _secret(ns: str, name: str, data: dict) -> dict:
    return {"apiVersion": "v1", "kind": "Secret", "metadata": {"name": name, "namespace": ns}, "type": "Opaque",
            "stringData": data}


def _longhorn(kid: str, secret: str) -> dict:
    return _secret("longhorn-system", "longhorn-garage",
                   {"AWS_ACCESS_KEY_ID": kid, "AWS_SECRET_ACCESS_KEY": secret, "AWS_ENDPOINTS": S3_ENDPOINT})


def _postgres_s3(kv: dict) -> dict:
    return _secret("postgres", "postgres-s3",
                   {"ACCESS_KEY_ID": kv["postgres-writer-id"], "ACCESS_SECRET_KEY": kv["postgres-writer-secret"],
                    "REGION": S3_REGION})


def _postgres_drill_s3(kv: dict) -> dict:
    return _secret("postgres-drill", "postgres-drill-s3",
                   {"REGION": S3_REGION,
                    "READER_ACCESS_KEY_ID": kv["postgres-drill-reader-id"],
                    "READER_ACCESS_SECRET_KEY": kv["postgres-drill-reader-secret"],
                    "STATUS_ACCESS_KEY_ID": kv["postgres-drill-status-id"],
                    "STATUS_ACCESS_SECRET_KEY": kv["postgres-drill-status-secret"]})


# Secrets made from garage-keys' values: their name -> (builder, the keys they need).
DERIVED = {
    "longhorn-garage": (lambda kv: _longhorn(kv["longhorn-writer-id"], kv["longhorn-writer-secret"]),
                        ["longhorn-writer"]),
    "postgres-s3": (_postgres_s3, ["postgres-writer"]),
    "postgres-drill-s3": (_postgres_drill_s3, ["postgres-drill-reader", "postgres-drill-status"]),
}


def make_secrets(keys: list[str]) -> list[dict]:
    """Fresh values for the five Secrets, in the order they are applied."""
    core = {"rpcSecret": secrets.token_hex(32), "adminToken": secrets.token_urlsafe(32),
            "metricsToken": secrets.token_urlsafe(32)}
    kv = {}
    for k in keys:
        kv[f"{k}-id"] = "GK" + secrets.token_hex(12)
        kv[f"{k}-secret"] = secrets.token_hex(32)
    return [_secret("garage", "garage-secrets", core), _secret("garage", "garage-keys", kv)] + \
        [build(kv) for build, _ in DERIVED.values()]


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
        if name in DERIVED and kept_keys is not None:
            build, needs = DERIVED[name]
            missing = [k for k in needs if f"{k}-id" not in kept_keys or f"{k}-secret" not in kept_keys]
            if missing:
                # A garage-keys made before the key was added: say so and go on (the others still matter).
                out.append(f"{ns}/{name}: skipped, garage-keys holds no {', '.join(missing)} key")
                continue
            s = build(kept_keys)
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
