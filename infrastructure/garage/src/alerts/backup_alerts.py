"""The USB stick's alerts (spec 6.7): a CronJob in garage reads the Proxmox host's two status
objects from backup-status, keeps one issue open per ongoing incident (found again by a marker in its body,
so a repeat comments instead of filing a second), closes it when the next good result arrives, and exports the
numbers as OTel gauges (OTLP/HTTP when OTEL_EXPORTER_OTLP_ENDPOINT is set, else one log line each).

Standard library only. Env: S3_ENDPOINT, S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY (backup-status-reader), GITHUB_REPO,
GITHUB_TOKEN (optional: without it the job reports and files nothing), GITHUB_LABEL (optional: the issues' label),
GITHUB_API, and the thresholds in Cfg.
"""
from __future__ import annotations

import dataclasses
import datetime as dt
import hashlib
import hmac
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

TITLES = {
    "copy-failed": "stick: copy failed", "no-copy": "stick: no copy", "nearly-full": "stick: nearly full",
    "drill-failed": "stick: drill failed", "no-drill": "stick: no drill",
    "cant-read-status": "stick: can't read status", "missing": "stick: missing",
    "token-expiring": "stick: alert token expiring",
}
MARK = "<!-- kit-usb-incident: {} -->"
MARK_RE = re.compile(r"<!-- kit-usb-incident: ([a-z-]+) -->")
EMPTY_SHA = hashlib.sha256(b"").hexdigest()
DRILL_FAILED = {"restore-failed", "mismatch", "check-failed", "error"}


@dataclasses.dataclass
class Cfg:
    stale_night_hours: float = 26
    stale_drill_days: float = 8
    alert_pct: float = 80
    missing_days: int = 7
    token_days: float = 30

    @classmethod
    def from_env(cls, env) -> "Cfg":
        c = cls()
        for f, name in (("stale_night_hours", "STALE_NIGHT_HOURS"), ("stale_drill_days", "STALE_DRILL_DAYS"),
                        ("alert_pct", "ALERT_PCT"), ("missing_days", "USB_MISSING_ALERT_DAYS"),
                        ("token_days", "TOKEN_WARN_DAYS")):
            if env.get(name):
                setattr(c, f, type(getattr(c, f))(env[name]))
        return c


def parse_time(s) -> dt.datetime | None:
    if not s:
        return None
    try:
        t = dt.datetime.fromisoformat(str(s).replace("Z", "+00:00"))
    except ValueError:
        return None
    return t if t.tzinfo else t.replace(tzinfo=dt.timezone.utc)


def incidents(proxmox, drill, now, cfg, read_error=None, token_expiry=None) -> dict[str, str]:
    """Incident id -> what to say about it, for each spec 6.7 row that holds now."""
    out: dict[str, str] = {}
    if token_expiry is not None and token_expiry - now <= dt.timedelta(days=cfg.token_days):
        out["token-expiring"] = (f"The stick alerts' GitHub token expires {token_expiry:%Y-%m-%d}. Make a new one "
                                 "(Issues read and write on JeffBasso/pcb-design-kit, one year), paste it into the "
                                 "host script's step 10 and run the Proxmox paste.")
    if read_error:
        out["cant-read-status"] = f"The alert job couldn't read backup-status from Garage: {read_error}"
        return out
    p = proxmox or {}
    ran = parse_time(p.get("ran_at"))
    if ran is None or now - ran > dt.timedelta(hours=cfg.stale_night_hours):
        out["no-copy"] = ("No nightly copy has reported since "
                          f"{ran:%Y-%m-%d %H:%M} UTC." if ran else "No nightly copy has ever reported.") + \
                         " Check the Proxmox host's kit-usb-backup.timer (systemctl status kit-usb-backup)."
    elif p.get("result") in ("error", "no-space"):
        out["copy-failed"] = f"The {ran:%Y-%m-%d} night ended `{p.get('result')}`: {p.get('error') or 'no message'}"
    elif p.get("result") == "missing" and int(p.get("missing_nights") or 0) >= cfg.missing_days:
        out["missing"] = f"The stick hasn't been plugged into the Proxmox host for {p.get('missing_nights')} nights."
    pct = p.get("stick_used_pct")
    if pct is not None and float(pct) >= cfg.alert_pct:
        out["nearly-full"] = f"The stick is {pct} % full (alert at {cfg.alert_pct:g} %). Fit a bigger stick."
    d = drill or {}
    dran = parse_time(d.get("ran_at"))
    if dran is None or now - dran > dt.timedelta(days=cfg.stale_drill_days):
        out["no-drill"] = (f"No restore drill has reported since {dran:%Y-%m-%d}." if dran
                           else "No restore drill has ever reported.") + \
                          " Check the Proxmox host's kit-usb-drill.timer."
    elif d.get("drill_result") in DRILL_FAILED:
        out["drill-failed"] = (f"The {dran:%Y-%m-%d} drill ended `{d.get('drill_result')}`: "
                               f"{d.get('error') or 'no message'}")
    return out


def incident_of(body) -> str | None:
    m = MARK_RE.search(body or "")
    return m.group(1) if m else None


def reconcile(gh, open_now: dict[str, str]) -> list[str]:
    """Files, comments on and closes issues so exactly the incidents in open_now are open."""
    actions = []
    existing = gh.open_incidents()
    for inc, text in sorted(open_now.items()):
        if inc in existing:
            gh.comment(existing[inc], f"Still happening ({dt.date.today():%Y-%m-%d}): {text}")
            actions.append(f"commented on #{existing[inc]} ({inc})")
        else:
            n = gh.create(TITLES[inc], f"{MARK.format(inc)}\n{text}\n\nFiled by the USB stick's alert job. "
                                       "It closes this issue itself once the next good result arrives.")
            actions.append(f"opened #{n} ({inc})")
    if "cant-read-status" in open_now:
        return actions   # nothing else can be checked, so nothing else is closed
    for inc, n in sorted(existing.items()):
        if inc not in open_now:
            gh.comment(n, f"Resolved: the latest result is good ({dt.date.today():%Y-%m-%d}).")
            gh.close(n)
            actions.append(f"closed #{n} ({inc})")
    return actions


# ---------- S3 (SigV4) ----------
def sign_v4(method, host, path, query, headers, payload_hash, access_key, secret_key, region, amz_date,
            service="s3") -> dict[str, str]:
    h = {k.lower(): v.strip() for k, v in headers.items()}
    h.update({"host": host, "x-amz-content-sha256": payload_hash, "x-amz-date": amz_date})
    signed = ";".join(sorted(h))
    canonical = "\n".join([method, urllib.parse.quote(path, safe="/~"), query,
                           "".join(f"{k}:{h[k]}\n" for k in sorted(h)), signed, payload_hash])
    scope = f"{amz_date[:8]}/{region}/{service}/aws4_request"
    to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    key = ("AWS4" + secret_key).encode()
    for part in (amz_date[:8], region, service, "aws4_request"):
        key = hmac.new(key, part.encode(), hashlib.sha256).digest()
    sig = hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest()
    out = {k: v for k, v in h.items() if k != "host"}
    out["Authorization"] = f"AWS4-HMAC-SHA256 Credential={access_key}/{scope},SignedHeaders={signed},Signature={sig}"
    return out


def s3_get(env, bucket, key):
    """The object's bytes, or None when it doesn't exist. Raises on anything else."""
    u = urllib.parse.urlsplit(env.get("S3_ENDPOINT", "http://garage-s3.garage.svc.cluster.local:3900"))
    path = f"/{bucket}/{key}"
    headers = sign_v4("GET", u.netloc, path, "", {}, EMPTY_SHA, env["S3_ACCESS_KEY_ID"], env["S3_SECRET_ACCESS_KEY"],
                      env.get("S3_REGION", "garage"), dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ"))
    req = urllib.request.Request(f"{u.scheme}://{u.netloc}{urllib.parse.quote(path)}", headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.read()
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None
        raise RuntimeError(f"Garage answered {e.code} for {bucket}/{key}: {e.read()[:200]!r}") from None


def read_statuses(env):
    """(proxmox, drill, read_error)."""
    out = []
    try:
        for key in ("proxmox.json", "drill.json"):
            raw = s3_get(env, "backup-status", key)
            try:
                out.append(json.loads(raw) if raw is not None else None)
            except ValueError:
                raise RuntimeError(f"backup-status/{key} isn't JSON") from None
    except Exception as e:  # noqa: BLE001 - any failure here is the cant-read-status incident
        return None, None, str(e) or type(e).__name__
    return out[0], out[1], None


# ---------- GitHub ----------
def parse_token_expiry(value) -> dt.datetime | None:
    """GitHub's github-authentication-token-expiration header: '2027-12-01 12:00:00 UTC' or with a -0500 offset."""
    if not value:
        return None
    value = value.strip().replace(" UTC", " +0000")
    try:
        return dt.datetime.strptime(value, "%Y-%m-%d %H:%M:%S %z").astimezone(dt.timezone.utc)
    except ValueError:
        return None


class GitHub:
    def __init__(self, token, repo, api="https://api.github.com", label=""):
        self.token, self.repo, self.api, self.label = token, repo, api.rstrip("/"), label
        self.login = None
        self.expiry = None

    def _call(self, method, path, data=None):
        req = urllib.request.Request(self.api + path, method=method,
                                     data=json.dumps(data).encode() if data is not None else None,
                                     headers={"Authorization": f"Bearer {self.token}",
                                              "Accept": "application/vnd.github+json",
                                              "X-GitHub-Api-Version": "2022-11-28",
                                              "User-Agent": "kit-usb-backup-alerts",
                                              "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=30) as r:
            body = r.read()
            return (json.loads(body) if body else None), r.headers

    def whoami(self):
        me, headers = self._call("GET", "/user")
        self.login = me["login"]
        self.expiry = parse_token_expiry(headers.get("github-authentication-token-expiration"))

    def open_incidents(self):
        out = {}
        for page in range(1, 6):
            q = {"state": "open", "creator": self.login, "per_page": 100, "page": page}
            if self.label:
                q["labels"] = self.label
            q = urllib.parse.urlencode(q)
            issues, _ = self._call("GET", f"/repos/{self.repo}/issues?{q}")
            for i in issues:
                inc = incident_of(i.get("body"))
                if inc and "pull_request" not in i:
                    out.setdefault(inc, i["number"])
            if len(issues) < 100:
                break
        return out

    def create(self, title, body):
        data = {"title": title, "body": body}
        if self.label:
            data["labels"] = [self.label]
        i, _ = self._call("POST", f"/repos/{self.repo}/issues", data)
        return i["number"]

    def comment(self, number, body):
        self._call("POST", f"/repos/{self.repo}/issues/{number}/comments", {"body": body})

    def close(self, number):
        self._call("PATCH", f"/repos/{self.repo}/issues/{number}", {"state": "closed", "state_reason": "completed"})


# ---------- OTel ----------
def metrics(proxmox, drill) -> list[tuple[str, float]]:
    out = []
    p = proxmox or {}
    if p.get("result") == "ok" and parse_time(p.get("ran_at")):
        out.append(("kit_usb_backup_last_success_timestamp", parse_time(p["ran_at"]).timestamp()))
    for name, key in (("kit_usb_backup_added_bytes", "added_bytes"), ("kit_usb_backup_repo_bytes", "repo_bytes"),
                      ("kit_usb_backup_snapshots_kept", "snapshots_kept")):
        if p.get(key) is not None:
            out.append((name, p[key]))
    if p.get("stick_used_pct") is not None:
        out.append(("kit_usb_backup_stick_used_ratio", float(p["stick_used_pct"]) / 100))
    d = drill or {}
    if d.get("drill_result") == "ok" and parse_time(d.get("ran_at")):
        out.append(("kit_usb_drill_last_success_timestamp", parse_time(d["ran_at"]).timestamp()))
    return out


def export(points, env, now) -> None:
    endpoint = env.get("OTEL_EXPORTER_OTLP_ENDPOINT")
    if not endpoint:
        for name, value in points:
            print(f"metric {name} {value:g}" if isinstance(value, float) else f"metric {name} {value}")
        return
    ns = str(int(now.timestamp() * 1e9))
    body = {"resourceMetrics": [{
        "resource": {"attributes": [{"key": "service.name", "value": {"stringValue": "kit-usb-backup"}}]},
        "scopeMetrics": [{"scope": {"name": "backup_alerts"}, "metrics": [
            {"name": n, "gauge": {"dataPoints": [{"asDouble": float(v), "timeUnixNano": ns}]}} for n, v in points]}]}]}
    req = urllib.request.Request(endpoint.rstrip("/") + "/v1/metrics", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=30):
        pass
    print(f"pushed {len(points)} gauges to {endpoint}")


def main(now=None, env=None) -> int:
    env = os.environ if env is None else env
    now = now or dt.datetime.now(dt.timezone.utc)
    proxmox, drill, read_error = read_statuses(env)
    gh = None
    if env.get("GITHUB_TOKEN"):
        gh = GitHub(env["GITHUB_TOKEN"], env.get("GITHUB_REPO", "JeffBasso/pcb-design-kit"),
                    env.get("GITHUB_API", "https://api.github.com"), env.get("GITHUB_LABEL", ""))
        gh.whoami()
    found = incidents(proxmox, drill, now, Cfg.from_env(env), read_error, gh.expiry if gh else None)
    for inc, text in sorted(found.items()):
        print(f"{TITLES[inc]}: {text}")
    if not found:
        print("stick: all good")
    try:
        export(metrics(proxmox, drill), env, now)
    except Exception as e:  # noqa: BLE001 - the gauges never stop the alerts
        print(f"couldn't push the gauges: {e}", file=sys.stderr)
    if gh is None:
        print("no GitHub token: filed nothing")
        return 0
    for a in reconcile(gh, found):
        print(a)
    return 0


if __name__ == "__main__":
    sys.exit(main())
