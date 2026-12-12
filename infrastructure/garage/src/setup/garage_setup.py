"""Garage's setup, run by the garage-setup Job on every rerun (spec 5.3). Idempotent, through Garage's admin API v2:

1. the layout, if the node has none: zone GARAGE_ZONE, capacity GARAGE_CAPACITY, applied;
2. the buckets in plan.json, if missing;
3. every key in plan.json, imported if missing from GARAGE_KEYS_DIR (<key>-id, <key>-secret), with its grants;
4. each bucket's quota from GARAGE_QUOTA_<BUCKET> (upper case, "-" as "_").

It never deletes or narrows anything: a key with another secret, a grant beyond the plan, or a layout other than the
one it would make is printed as "drift: ..." and left alone. Prints "changed: ..." per change, and last
"garage-setup: <n> changes, <m> drift". Exit 0, or 1 on an API error or a missing input.

Env: GARAGE_ADMIN_URL, GARAGE_ADMIN_TOKEN, GARAGE_PLAN, GARAGE_KEYS_DIR, GARAGE_ZONE, GARAGE_CAPACITY and the quotas.
Standard library only: it runs in a plain Python image.
"""
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

UNITS = {"": 1, "K": 1000, "M": 1000**2, "G": 1000**3, "T": 1000**4,
         "KI": 1 << 10, "MI": 1 << 20, "GI": 1 << 30, "TI": 1 << 40}


class SetupError(Exception):
    pass


def parse_size(s: str) -> int:
    """'20GiB', '80Gi', '512MiB', '1024' to bytes."""
    m = re.fullmatch(r"\s*(\d+)\s*([KMGT]i?)?B?\s*", s, re.I)
    if not m:
        raise ValueError(f"not a size: {s!r}")
    return int(m.group(1)) * UNITS[(m.group(2) or "").upper()]


class Admin:
    """Garage's admin API v2. Retries a refused connection or a 5xx until wait_seconds have passed."""

    def __init__(self, url: str, token: str, wait_seconds: float = 300, retry_every: float = 5):
        self.url, self.token = url.rstrip("/"), token
        self.wait_seconds, self.retry_every = wait_seconds, retry_every

    def call(self, method: str, name: str, query: dict | None = None, body: dict | None = None):
        """Returns (status, json). A 4xx comes back to the caller; a 5xx or no answer is retried."""
        url = f"{self.url}/v2/{name}" + (f"?{urllib.parse.urlencode(query)}" if query else "")
        data = json.dumps(body).encode() if body is not None else None
        deadline = time.monotonic() + self.wait_seconds
        while True:
            req = urllib.request.Request(url, data=data, method=method,
                                         headers={"Authorization": f"Bearer {self.token}",
                                                  "Content-Type": "application/json"})
            try:
                with urllib.request.urlopen(req, timeout=30) as r:
                    raw = r.read()
                    return r.status, (json.loads(raw) if raw else {})
            except urllib.error.HTTPError as e:
                raw = e.read()
                if e.code < 500:
                    try:
                        return e.code, json.loads(raw) if raw else {}
                    except ValueError:
                        return e.code, {"message": raw.decode(errors="replace")}
                why = f"HTTP {e.code}"
            except (urllib.error.URLError, OSError) as e:
                why = str(getattr(e, "reason", e))
            if time.monotonic() >= deadline:
                raise SetupError(f"{method} {name}: no answer from Garage's admin API ({why})")
            time.sleep(self.retry_every)

    def ok(self, method: str, name: str, query: dict | None = None, body: dict | None = None) -> dict:
        status, out = self.call(method, name, query, body)
        if status >= 300:
            raise SetupError(f"{method} {name}: HTTP {status} {out}")
        return out

    def find(self, name: str, query: dict) -> dict | None:
        """A GetXInfo lookup: None when Garage says there's no such thing."""
        status, out = self.call("GET", name, query)
        if status in (400, 404) and str(out.get("code", "")).startswith("NoSuch"):
            return None
        if status >= 300:
            raise SetupError(f"GET {name}: HTTP {status} {out}")
        return out


class Run:
    def __init__(self):
        self.changes = 0
        self.drift = 0

    def changed(self, what: str):
        self.changes += 1
        print(f"changed: {what}", flush=True)

    def drifted(self, what: str):
        self.drift += 1
        print(f"drift: {what}", flush=True)


def _layout(api: Admin, env: dict, run: Run):
    zone, capacity = env.get("GARAGE_ZONE", "kit"), parse_size(env["GARAGE_CAPACITY"])
    layout = api.ok("GET", "GetClusterLayout")
    if layout["roles"]:
        for r in layout["roles"]:
            if r.get("zone") != zone or r.get("capacity") != capacity:
                run.drifted(f"layout: node {r['id'][:16]} is zone {r.get('zone')}, capacity {r.get('capacity')}; "
                            f"the values say {zone}, {capacity}")
        return
    nodes = [n for n in api.ok("GET", "GetClusterStatus")["nodes"] if n.get("isUp")]
    if len(nodes) != 1:
        raise SetupError(f"layout: want exactly one node up, found {len(nodes)}")
    api.ok("POST", "UpdateClusterLayout",
           body={"roles": [{"id": nodes[0]["id"], "zone": zone, "tags": [], "capacity": capacity}]})
    api.ok("POST", "ApplyClusterLayout", body={"version": layout["version"] + 1})
    run.changed(f"layout: node {nodes[0]['id'][:16]} in zone {zone}, capacity {capacity}")


def _quota_var(bucket: str) -> str:
    return "GARAGE_QUOTA_" + bucket.upper().replace("-", "_")


def run(api: Admin, plan: dict, env: dict, keys: dict) -> tuple[int, int]:
    """Brings Garage to the plan. keys: key name -> (access key id, secret). Returns (changes, drift)."""
    r = Run()
    _layout(api, env, r)

    buckets = {}
    for alias in plan["buckets"]:
        b = api.find("GetBucketInfo", {"globalAlias": alias})
        if b is None:
            b = api.ok("POST", "CreateBucket", body={"globalAlias": alias})
            r.changed(f"bucket {alias} created")
        buckets[alias] = b

    for name, grants in plan["keys"].items():
        kid, secret = keys[name]
        k = api.find("GetKeyInfo", {"id": kid, "showSecretKey": "true"})
        if k is None:
            api.ok("POST", "ImportKey", body={"accessKeyId": kid, "secretAccessKey": secret, "name": name})
            r.changed(f"key {name} imported")
        elif k.get("secretAccessKey") not in (None, secret):
            r.drifted(f"key {name} ({kid}) has another secret than its Secret; left as it is")
        for alias in plan["buckets"]:
            want = grants.get(alias, "")
            have = next((x["permissions"] for x in buckets[alias].get("keys", []) if x["accessKeyId"] == kid), {})
            need = {"read": "r" in want, "write": "w" in want, "owner": False}
            missing = {f: True for f, on in need.items() if on and not have.get(f)}
            extra = [f for f in ("read", "write", "owner") if have.get(f) and not need[f]]
            if missing:
                api.ok("POST", "AllowBucketKey", body={"bucketId": buckets[alias]["id"], "accessKeyId": kid,
                                                       "permissions": missing})
                r.changed(f"{name} on {alias}: {', '.join(missing)} granted")
            if extra:
                r.drifted(f"{name} on {alias} also has {', '.join(extra)}, beyond the plan; left as it is")

    for alias in plan["buckets"]:
        var = _quota_var(alias)
        if var not in env:
            continue
        want = {"maxSize": parse_size(env[var]), "maxObjects": None}
        have = buckets[alias].get("quotas") or {}
        if (have.get("maxSize"), have.get("maxObjects")) != (want["maxSize"], None):
            api.ok("POST", "UpdateBucket", query={"id": buckets[alias]["id"]}, body={"quotas": want})
            r.changed(f"bucket {alias}: quota {env[var]}")
    return r.changes, r.drift


def read_keys(keys_dir: Path, names) -> dict:
    out = {}
    for n in names:
        try:
            out[n] = ((keys_dir / f"{n}-id").read_text().strip(), (keys_dir / f"{n}-secret").read_text().strip())
        except OSError as e:
            raise SetupError(f"key {n}: {e}") from e
    return out


def main() -> int:
    env = dict(os.environ)
    try:
        plan = json.loads(Path(env["GARAGE_PLAN"]).read_text(encoding="utf-8"))
        keys = read_keys(Path(env["GARAGE_KEYS_DIR"]), plan["keys"])
        api = Admin(env["GARAGE_ADMIN_URL"], env["GARAGE_ADMIN_TOKEN"])
        changes, drift = run(api, plan, env, keys)
    except (SetupError, KeyError, ValueError) as e:
        print(f"garage-setup: failed: {e}", file=sys.stderr, flush=True)
        return 1
    print(f"garage-setup: {changes} changes, {drift} drift", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
