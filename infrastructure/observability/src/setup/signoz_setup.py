"""signoz-setup: puts SigNoz (v0.154) into the state plan.json describes, and says what it changed.

It signs in as SigNoz's root user, then sets retention for traces, logs and metrics, keeps the service account an
MCP uses (an Editor with one key, kept in the Secret observability/signoz-editor-key), keeps the dashboards plan.json
lists (by their name; a dashboard it didn't make is never read or touched) and the "Claude views" list on the
Dashboards page. A rerun changes nothing and ends "0 changes, 0 drift". A "change" follows a new input; "drift" is
something put back after it was changed by hand. What was last applied is kept in the same Secret, as hashes.

It prints no secret, no key and no answer from SigNoz: only names, counts and HTTP codes. Standard library only.
"""
import base64
import hashlib
import json
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

READY_TRIES, READY_WAIT = 60, 5        # SigNoz may still be starting: up to 5 minutes
TRIES, WAIT = 4, 5                     # a refused connection or an HTTP 5xx is tried again, 4 times in all
SECRET = "signoz-editor-key"
NAMESPACE = "observability"
KUBE_CA = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
KUBE_TOKEN_FILE = "/var/run/secrets/kubernetes.io/serviceaccount/token"
TIMEOUT = 30
DASHBOARD_ID = re.compile(r"dashboard-id:([a-z0-9-]+)")   # in a link: the id of that dashboard here


class Fail(Exception):
    """A failure whose message is safe to print."""


def _request(method: str, url: str, body=None, headers=None):
    """One HTTP call; returns (status, JSON answer or {}). Status 0: no connection."""
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method, headers=dict(headers or {}))
    if data is not None:
        req.add_header("Content-Type", "application/json")
    ctx = ssl.create_default_context(cafile=KUBE_CA) if url.startswith("https://") and os.path.exists(KUBE_CA) else None
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT, context=ctx) as r:
            status, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        status, raw = e.code, e.read()
    except (urllib.error.URLError, OSError):
        return 0, {}
    try:
        return status, (json.loads(raw) if raw else {})
    except ValueError:
        return status, {}


def _sha(value) -> str:
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()[:16]


def _holds(have, want) -> bool:
    """True when `have` holds everything in `want` (SigNoz adds fields of its own to what it keeps)."""
    if isinstance(want, dict):
        return isinstance(have, dict) and all(k in have and _holds(have[k], v) for k, v in want.items())
    if isinstance(want, list):
        return isinstance(have, list) and len(have) == len(want) and all(_holds(h, w) for h, w in zip(have, want))
    return have == want


class Setup:
    def __init__(self, env, setup_dir: Path):
        self.env, self.dir = env, Path(setup_dir)
        self.base = env["SIGNOZ_URL"].rstrip("/") + "/api"
        self.kube = env.get("KUBE_API", "https://kubernetes.default.svc").rstrip("/")
        token = env.get("KUBE_TOKEN") or Path(KUBE_TOKEN_FILE).read_text(encoding="utf-8").strip()
        self.kube_auth = {"Authorization": f"Bearer {token}"}
        self.plan = json.loads((self.dir / "plan.json").read_text(encoding="utf-8"))
        self.auth = {}
        self.changes = self.drift = 0
        self.secret, self.applied, self.new_key = None, {}, None

    # --- plumbing ---------------------------------------------------------------------------------------------------
    def call(self, what, method, path, body=None, ok=(200,), headers=None, url=None):
        url = url or self.base + path
        for attempt in range(1, TRIES + 1):
            status, answer = _request(method, url, body, headers if headers is not None else self.auth)
            if status in ok:
                return status, answer
            if status and status < 500:
                raise Fail(f"{what}: HTTP {status}")
            if attempt < TRIES:
                time.sleep(WAIT)
        raise Fail(f"{what}: {'no answer' if not status else f'HTTP {status}'} after {TRIES} tries")

    def say(self, line):
        print(line, flush=True)

    def count(self, recorded, wanted):
        """A fix counts as drift when the input is what was applied last time, otherwise as a change."""
        if recorded == wanted:
            self.drift += 1
            return "put back"
        self.changes += 1
        return "set"

    # --- steps --------------------------------------------------------------------------------------------------------
    def wait_ready(self):
        for attempt in range(READY_TRIES):
            status, _ = _request("GET", self.base + "/v2/readyz", None, {})
            if status == 200:
                return
            time.sleep(READY_WAIT)
        raise Fail(f"SigNoz didn't become ready in {READY_TRIES * READY_WAIT} s")

    def sign_in(self):
        email = self.env["SIGNOZ_EMAIL"]
        _, ctx = self.call("finding SigNoz's organisation", "GET",
                           "/v2/sessions/context?" + urllib.parse.urlencode({"email": email, "ref": ""}), headers={})
        orgs = (ctx.get("data") or {}).get("orgs") or []
        if len(orgs) != 1:
            raise Fail(f"finding SigNoz's organisation: {len(orgs)} found, want 1")
        _, tok = self.call("signing in to SigNoz", "POST", "/v2/sessions/email_password", headers={},
                           body={"email": email, "password": self.env["SIGNOZ_PASSWORD"], "orgId": orgs[0]["id"]})
        self.auth = {"Authorization": f"Bearer {tok['data']['accessToken']}"}

    def load_state(self):
        status, s = _request("GET", f"{self.kube}/api/v1/namespaces/{NAMESPACE}/secrets/{SECRET}", None, self.kube_auth)
        if status == 404:
            return
        if status != 200:
            raise Fail(f"{NAMESPACE}/{SECRET}: can't read it (HTTP {status})")
        self.secret = {k: base64.b64decode(v).decode() for k, v in (s.get("data") or {}).items()}
        try:
            self.applied = json.loads(self.secret.get("applied", "{}"))
        except ValueError:
            self.applied = {}

    def retention(self):
        done = self.applied.setdefault("retention", {})
        for kind in ("traces", "metrics", "logs"):
            days = int(self.env[f"RETENTION_{kind.upper()}_DAYS"].rpartition("=")[2])   # "days=7", or a bare "7"
            if kind == "logs":
                _, now = self.call("reading logs retention", "GET", "/v2/settings/ttl")
                pending, have = now.get("status") == "pending", now.get("default_ttl_days")
            else:
                _, now = self.call(f"reading {kind} retention", "GET", f"/v1/settings/ttl?type={kind}")
                hours = now.get(f"{kind}_ttl_duration_hrs")
                pending, have = now.get("status") == "pending", (None if hours is None else hours // 24 if hours % 24 == 0
                                                                   else hours / 24)
            if pending:
                self.say(f"{kind} retention: a change is still running, left as it is")
                continue
            if have != days:
                if kind == "logs":
                    self.call("setting logs retention", "POST", "/v2/settings/ttl",
                              body={"type": "logs", "defaultTTLDays": days, "ttlConditions": []})
                else:
                    self.call(f"setting {kind} retention", "POST", f"/v1/settings/ttl?type={kind}&duration={days * 24}h")
                self.say(f"{kind} retention: {self.count(done.get(kind), days)} to {days} days")
            done[kind] = days

    def editor_key(self):
        name = self.plan["account"]
        key = (self.secret or {}).get("key")
        if key:
            status, _ = _request("GET", self.base + "/v1/service_accounts/me", None, {"SIGNOZ-API-KEY": key})
            if status == 200:
                return
            if status not in (401, 403):
                raise Fail(f"checking the {name} key: HTTP {status}")
        q = urllib.parse.urlencode({"query": f"name = '{name}'", "limit": 200, "offset": 0})
        _, found = self.call("listing service accounts", "GET", f"/v1/service_accounts?{q}")
        rows = [a for a in found["data"]["serviceAccounts"] if a["name"] == name]
        if rows:
            sa = rows[0]["id"]
        else:
            _, made = self.call(f"making service account {name}", "POST", "/v1/service_accounts", body={"name": name},
                                ok=(201,))
            sa = made["data"]["id"]
        _, roles = self.call("listing roles", "GET", "/v1/roles")
        editor = [r["id"] for r in roles["data"] if r["name"] == "signoz-editor"]
        if not editor:
            raise Fail("listing roles: no signoz-editor")
        self.call(f"making {name} an Editor", "POST", "/v1/service_account_roles",
                  body={"serviceAccountId": sa, "roleId": editor[0]}, ok=(200, 201))
        _, keys = self.call(f"listing {name}'s keys", "GET", f"/v1/service_accounts/{sa}/keys")
        for k in keys["data"]:
            if k["name"] == name:
                self.call(f"removing {name}'s old key", "DELETE", f"/v1/service_accounts/{sa}/keys/{k['id']}",
                          ok=(204, 404))
        _, made = self.call(f"making {name}'s key", "POST", f"/v1/service_accounts/{sa}/keys",
                            body={"name": name, "expiresAt": 0}, ok=(201,))
        self.new_key = made["data"]["key"]
        how = "replaced (the old one no longer worked)" if key else "made"
        if key:
            self.drift += 1
        else:
            self.changes += 1
        self.say(f"{name}: an Editor; its key {how}, kept in {NAMESPACE}/{SECRET}")

    def _dashboard(self, file, ids):
        """A dashboard's file, with this SigNoz's own ids in the links to dashboards that were put here before it."""
        def own(m):
            if m[1] not in ids:
                raise Fail(f"{file}: links to {m[1]}, which plan.json doesn't list before it")
            return ids[m[1]]
        return json.loads(DASHBOARD_ID.sub(own, (self.dir / file).read_text(encoding="utf-8")))

    def dashboards(self):
        done = self.applied.setdefault("dashboards", {})
        rows, offset = [], 0
        while True:
            _, page = self.call("listing dashboards", "GET", f"/v2/dashboards?limit=200&offset={offset}")
            rows += page["data"]["dashboards"]
            offset += 200
            if offset >= page["data"]["total"]:
                break
        by_name = {r["name"]: r for r in rows}
        ids = {}
        for file in self.plan["dashboards"]:
            want = self._dashboard(file, ids)
            name, sha = want["name"], _sha(want)
            row = by_name.get(name)
            if row is None:
                _, made = self.call(f"making dashboard {name}", "POST", "/v2/dashboards", body=want, ok=(201,))
                ids[name] = made["data"]["id"]
                self.say(f"{name}: {'made again' if done.get(name) == sha else 'made'}")
                self.count(done.get(name), sha)
            else:
                ids[name] = row["id"]
                _, have = self.call(f"reading dashboard {name}", "GET", f"/v2/dashboards/{row['id']}")
                have = have["data"]
                if not all(_holds(have.get(k), want[k]) for k in ("name", "tags", "spec")):
                    if row.get("locked") or have.get("locked"):
                        self.say(f"{name}: locked, left as it is (unlock it in SigNoz to have it put back)")
                        continue
                    self.call(f"updating dashboard {name}", "PUT", f"/v2/dashboards/{row['id']}", body=want)
                    self.say(f"{name}: {self.count(done.get(name), sha)}")
            done[name] = sha

    def views(self):
        want = self.plan["view"]
        _, found = self.call("listing dashboard views", "GET", "/v2/dashboard_views")
        rows = [v for v in found["data"]["views"] if v["name"] == want["name"]]
        recorded, sha = self.applied.get("view"), _sha(want)
        if not rows:
            self.call("making the dashboard view", "POST", "/v2/dashboard_views", body=want, ok=(201,))
            self.say(f"{want['name']}: {self.count(recorded, sha)}")
        elif not _holds(rows[0].get("data"), want["data"]):
            self.call("updating the dashboard view", "PUT", f"/v2/dashboard_views/{rows[0]['id']}", body=want)
            self.say(f"{want['name']}: {self.count(recorded, sha)}")
        self.applied["view"] = sha

    def save_state(self):
        key = self.new_key or (self.secret or {}).get("key")
        applied = json.dumps(self.applied, sort_keys=True)
        if self.secret is not None and self.new_key is None and self.secret.get("applied") == applied:
            return
        body = {"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                "metadata": {"name": SECRET, "namespace": NAMESPACE, "labels": {"app.kubernetes.io/part-of": "signoz-setup"}},
                "stringData": {"key": key or "", "applied": applied}}
        path = f"/api/v1/namespaces/{NAMESPACE}/secrets"
        if self.secret is None:
            self.call(f"making {NAMESPACE}/{SECRET}", "POST", "", body=body, ok=(201,), headers=self.kube_auth,
                      url=self.kube + path)
        else:
            self.call(f"updating {NAMESPACE}/{SECRET}", "PUT", "", body=body, ok=(200,), headers=self.kube_auth,
                      url=f"{self.kube}{path}/{SECRET}")

    def run(self):
        self.wait_ready()
        self.sign_in()
        self.load_state()
        self.retention()
        self.editor_key()
        self.dashboards()
        self.views()
        self.save_state()
        self.say(f"{self.changes} changes, {self.drift} drift")


def main(env=None, setup_dir=None) -> int:
    env = os.environ if env is None else env
    try:
        Setup(env, Path(setup_dir or os.environ.get("SETUP_DIR", Path(__file__).parent))).run()
        return 0
    except Fail as e:
        print(f"signoz-setup: failed: {e}", file=sys.stderr, flush=True)
    except Exception as e:  # an unexpected answer: its type only, never its text (it may hold what SigNoz sent)
        print(f"signoz-setup: failed: {type(e).__name__}", file=sys.stderr, flush=True)
    return 1


if __name__ == "__main__":
    sys.exit(main())
