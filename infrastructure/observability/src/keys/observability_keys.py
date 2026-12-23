"""The telemetry stack's passwords, for a cluster with no private repo (the standalone entry, CI, a throwaway):

  observability/signoz-admin       email and password of SigNoz's sign-in (its root user); the address reaches nobody
  observability/clickhouse-admin   password, and password_sha256 for ClickHouse (SigNoz, its collector, the setup Job)
  observability/clickhouse-reader  password (the telemetry MCP's), and password_sha256: ClickHouse gets only the hash
  observability/telemetry-mcp      token: what a caller of the telemetry MCP must send
  observability/otlp-senders       host and desktop: one token per collector outside the cluster (the /otlp way in)

--apply (the observability-keys Job): creates each one that is missing and never changes one that exists. It also
copies Garage's metrics token (garage/garage-secrets, metricsToken) into observability/garage-metrics (token), for
the collector's scrape of Garage; with no Garage yet it says so and goes on.
--print: all five as JSON documents on stdout, fresh values, for a private repo's SOPS files (pipe it to sops, never
to disk); garage-metrics comes from Garage's own file there. Standard library only.
"""
import argparse
import base64
import hashlib
import json
import os
import secrets
import ssl
import string
import sys
import urllib.error
import urllib.request
from pathlib import Path

SA = Path("/var/run/secrets/kubernetes.io/serviceaccount")
NAMESPACE = "observability"
ADMIN_EMAIL = "admin" + "@example.com"   # reserved for examples: SigNoz needs an address, and this one reaches nobody


def _secret(name: str, data: dict) -> dict:
    return {"apiVersion": "v1", "kind": "Secret", "metadata": {"name": name, "namespace": NAMESPACE},
            "type": "Opaque", "stringData": data}


def signoz_password() -> str:
    """A password SigNoz accepts: at least 12 characters, with a lower- and an upper-case letter, a digit and a symbol."""
    letters = string.ascii_letters + string.digits
    return ("".join(secrets.choice(letters) for _ in range(28)) + secrets.choice(string.ascii_lowercase)
            + secrets.choice(string.ascii_uppercase) + secrets.choice(string.digits) + secrets.choice("!#%+-.:=@^_~"))


def _hashed(password: str) -> dict:
    return {"password": password, "password_sha256": hashlib.sha256(password.encode()).hexdigest()}


def make_secrets() -> list[dict]:
    """Fresh values for the Secrets, in the order they are applied."""
    return [_secret("signoz-admin", {"email": ADMIN_EMAIL, "password": signoz_password()}),
            _secret("clickhouse-admin", _hashed(secrets.token_urlsafe(32))),
            _secret("clickhouse-reader", _hashed(secrets.token_urlsafe(32))),
            _secret("telemetry-mcp", {"token": secrets.token_urlsafe(32)}),
            _secret("otlp-senders", {"host": secrets.token_urlsafe(32), "desktop": secrets.token_urlsafe(32)})]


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
    out = []
    for s in wanted:
        ns, name = s["metadata"]["namespace"], s["metadata"]["name"]
        code, _ = _request(f"{api}/api/v1/namespaces/{ns}/secrets", token, ctx, "POST", s)
        if code == 201:
            out.append(f"{ns}/{name}: created")
        elif code == 409:
            out.append(f"{ns}/{name}: already there, left as it is")
        else:
            raise RuntimeError(f"{ns}/{name}: the API answered HTTP {code}")
    return out


def copy_garage_token(api: str, token: str, ctx) -> str:
    """Copies Garage's metrics token into observability/garage-metrics, if it is missing; returns one line."""
    target = f"{NAMESPACE}/garage-metrics"
    code, got = _request(f"{api}/api/v1/namespaces/garage/secrets/garage-secrets", token, ctx, "GET")
    if code == 404:
        return f"{target}: not made, garage/garage-secrets isn't there (Garage's scrape waits)"
    if code != 200:
        raise RuntimeError(f"garage/garage-secrets: can't read it (HTTP {code})")
    value = (got.get("data") or {}).get("metricsToken")
    if not value:
        return f"{target}: not made, garage/garage-secrets holds no metricsToken"
    s = _secret("garage-metrics", {"token": base64.b64decode(value).decode()})
    code, _ = _request(f"{api}/api/v1/namespaces/{NAMESPACE}/secrets", token, ctx, "POST", s)
    if code == 201:
        return f"{target}: created"
    if code == 409:
        return f"{target}: already there, left as it is"
    raise RuntimeError(f"{target}: the API answered HTTP {code}")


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
    api, token = f"https://{host}:{port}", (SA / "token").read_text().strip()
    try:
        for line in apply(api, token, ctx, wanted) + [copy_garage_token(api, token, ctx)]:
            print(line, flush=True)
    except RuntimeError as e:
        print(f"observability-keys: failed: {e}", file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
