"""Postgres's passwords, for a cluster with no private repo (the standalone entry, CI, a throwaway):

  postgres/postgres-app            kubernetes.io/basic-auth: username app, a fresh password (the database's owner)
  postgres/postgres-drill          kubernetes.io/basic-auth: username drill, a fresh password (the canary's role)
  postgres-drill/postgres-drill    the same as postgres/postgres-drill: a restored copy keeps drill's password, so the
                                   restore drill logs in with it

--apply (the postgres-keys Job): creates each one that is missing and never changes one that exists. The copy in
postgres-drill always carries the password postgres/postgres-drill really holds.
--print: the three as JSON documents on stdout, fresh values, for a private repo's SOPS files (pipe it to sops, never
to disk). Standard library only.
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

SA = Path("/var/run/secrets/kubernetes.io/serviceaccount")


def _basic_auth(ns: str, name: str, user: str, password: str) -> dict:
    return {"apiVersion": "v1", "kind": "Secret", "metadata": {"name": name, "namespace": ns},
            "type": "kubernetes.io/basic-auth", "stringData": {"username": user, "password": password}}


def make_secrets() -> list[dict]:
    """Fresh values for the three Secrets, in the order they are applied."""
    drill = secrets.token_urlsafe(32)
    return [_basic_auth("postgres", "postgres-app", "app", secrets.token_urlsafe(32)),
            _basic_auth("postgres", "postgres-drill", "drill", drill),
            _basic_auth("postgres-drill", "postgres-drill", "drill", drill)]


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
    out, kept = [], None   # kept: postgres/postgres-drill's password as the cluster already holds it
    for s in wanted:
        ns, name = s["metadata"]["namespace"], s["metadata"]["name"]
        if (ns, name) == ("postgres-drill", "postgres-drill") and kept is not None:
            s = _basic_auth(ns, name, "drill", kept)
        code, _ = _request(f"{api}/api/v1/namespaces/{ns}/secrets", token, ctx, "POST", s)
        if code == 201:
            out.append(f"{ns}/{name}: created")
        elif code == 409:
            out.append(f"{ns}/{name}: already there, left as it is")
        else:
            raise RuntimeError(f"{ns}/{name}: the API answered HTTP {code}")
        if (ns, name) == ("postgres", "postgres-drill") and code == 409:
            code, got = _request(f"{api}/api/v1/namespaces/{ns}/secrets/{name}", token, ctx, "GET")
            if code != 200 or "password" not in got.get("data", {}):
                raise RuntimeError(f"{ns}/{name}: can't read its password (HTTP {code})")
            kept = base64.b64decode(got["data"]["password"]).decode()
    return out


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--apply", action="store_true")
    g.add_argument("--print", action="store_true")
    a = p.parse_args(argv)
    wanted = make_secrets()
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
        print(f"postgres-keys: failed: {e}", file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
