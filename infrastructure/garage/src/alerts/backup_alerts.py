"""The USB stick's alerts (spec 6.7): a CronJob in garage reads its host's two status objects from
backup-status (<host>.json and drill.json; BACKUP_HOST proxmox, the default, or hyperv), keeps one issue
open per ongoing incident (found again by a marker in its body, so a repeat comments instead of filing a second),
closes it when the next good result arrives, and exports the numbers as OTel gauges (OTLP/HTTP when
OTEL_EXPORTER_OTLP_ENDPOINT is set, else one log line each), each with its host. It also reads
postgres-drill.json, which Postgres's weekly restore drill writes, and reports it the same way.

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
# Postgres's weekly restore drill writes backup-status/postgres-drill.json; this job reports it too.
PG_TITLES = {"postgres-drill-failed": "postgres: restore drill failed",
             "postgres-drill-stale": "postgres: no passing drill in 8 days"}
MARK = "<!-- kit-usb-incident: {} -->"
MARK_RE = re.compile(r"<!-- kit-usb-incident: (?:([a-z]+)/)?([a-z-]+) -->")

# The host whose copy this cluster's job watches: Secret backup-alerts' optional `host`, missing = proxmox.
# Proxmox keeps the unprefixed markers and "stick:" titles it shipped with, so its open issues still match; every
# other host's markers carry the host, so two clusters filing into one repository never touch each other's issues.
HOSTS = {
    "proxmox": {
        "title": "stick", "where": "the Proxmox host",
        "night": "the Proxmox host's kit-usb-backup.timer (systemctl status kit-usb-backup)",
        "drill": "the Proxmox host's kit-usb-drill.timer",
        "token": "paste it into the host script's step 10 and run the Proxmox paste",
    },
    "hyperv": {
        "title": "stick (Hyper-V PC)", "where": "the PC",
        "night": "the PC's KitUsbBackup task (Get-ScheduledTaskInfo -TaskPath \\pcb-kit\\ -TaskName KitUsbBackup)"
                 " and C:\\ProgramData\\kit-backup\\log",
        "drill": "the PC's KitUsbDrill task (Get-ScheduledTaskInfo -TaskPath \\pcb-kit\\ -TaskName KitUsbDrill)",
        "token": "and paste it into the Hyper-V paste when it asks (remove the old one from Credential Manager,"
                 " pcb-kit/backup/alert-token, first)",
    },
}


def host_of(env) -> str:
    h = (env.get("BACKUP_HOST") or "proxmox").strip()
    if h not in HOSTS:
        raise ValueError(f"BACKUP_HOST is {h!r}; it must be one of {', '.join(HOSTS)}")
    return h


def marker(host, inc) -> str:
    return MARK.format(inc if host == "proxmox" else f"{host}/{inc}")


def title(host, inc) -> str:
    if inc in PG_TITLES:   # "postgres: ..." on Proxmox, "postgres (Hyper-V PC): ..." elsewhere
        return PG_TITLES[inc].replace("postgres", HOSTS[host]["title"].replace("stick", "postgres", 1), 1)
    return TITLES[inc].replace("stick", HOSTS[host]["title"], 1)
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


def first_drill_overdue(night, now, cfg) -> bool:
    """With no drill status yet: whether the weekly drill should have run by now. The stick's oldest copy says how
    long there has been something to drill. Without a good copy there is nothing to drill, and the copy has its own
    incident. A good night that doesn't say how old its copies are counts as overdue."""
    oldest = parse_time(night.get("oldest_snapshot"))
    if oldest is None:
        return night.get("result") == "ok"
    return now - oldest > dt.timedelta(days=cfg.stale_drill_days)


def incidents(proxmox, drill, now, cfg, read_error=None, token_expiry=None, host="proxmox") -> dict[str, str]:
    """Incident id -> what to say about it, for each spec 6.7 row that holds now. `proxmox` is the night's status
    for whichever host this job watches (the name is the original one)."""
    h = HOSTS[host]
    out: dict[str, str] = {}
    if token_expiry is not None and token_expiry - now <= dt.timedelta(days=cfg.token_days):
        out["token-expiring"] = (f"The stick alerts' GitHub token expires {token_expiry:%Y-%m-%d}. Make a new one "
                                 f"(Issues read and write on JeffBasso/pcb-design-kit, one year), {h['token']}.")
    if read_error:
        out["cant-read-status"] = f"The alert job couldn't read backup-status from Garage: {read_error}"
        return out
    p = proxmox or {}
    ran = parse_time(p.get("ran_at"))
    if ran is None or now - ran > dt.timedelta(hours=cfg.stale_night_hours):
        out["no-copy"] = ("No nightly copy has reported since "
                          f"{ran:%Y-%m-%d %H:%M} UTC." if ran else "No nightly copy has ever reported.") + \
                         f" Check {h['night']}."
    elif p.get("result") in ("error", "no-space"):
        out["copy-failed"] = f"The {ran:%Y-%m-%d} night ended `{p.get('result')}`: {p.get('error') or 'no message'}"
    elif p.get("result") == "missing" and int(p.get("missing_nights") or 0) >= cfg.missing_days:
        out["missing"] = f"The stick hasn't been plugged into {h['where']} for {p.get('missing_nights')} nights."
    pct = p.get("stick_used_pct")
    if pct is not None and float(pct) >= cfg.alert_pct:
        out["nearly-full"] = f"The stick is {pct} % full (alert at {cfg.alert_pct:g} %). Fit a bigger stick."
    d = drill or {}
    dran = parse_time(d.get("ran_at"))
    if first_drill_overdue(p, now, cfg) if dran is None else now - dran > dt.timedelta(days=cfg.stale_drill_days):
        out["no-drill"] = (f"No restore drill has reported since {dran:%Y-%m-%d}." if dran
                           else "No restore drill has ever reported.") + \
                          f" Check {h['drill']}."
    elif d.get("drill_result") in DRILL_FAILED:
        out["drill-failed"] = (f"The {dran:%Y-%m-%d} drill ended `{d.get('drill_result')}`: "
                               f"{d.get('error') or 'no message'}")
    return out


def postgres_incidents(pg, now, cfg) -> dict[str, str]:
    """Postgres's drill: none without a status (no Postgres here, or its drill is off)."""
    if pg is None:
        return {}
    out: dict[str, str] = {}
    logs = ("Open the drill's log: `kubectl -n postgres-drill get jobs` then "
            "`kubectl -n postgres-drill logs job/<the newest>`.")
    if pg.get("result") == "failed":
        failures = pg.get("failures") or ["no failure recorded"]
        out["postgres-drill-failed"] = (f"The restore drill scheduled for {pg.get('scheduled_for') or 'an unknown time'} "
                                        "failed:\n" + "".join(f"- {f}\n" for f in failures) + logs)
    last_ok, installed = parse_time(pg.get("last_ok")), parse_time(pg.get("installed_at"))
    since = last_ok or installed
    if since is None or now - since > dt.timedelta(days=cfg.stale_drill_days):
        out["postgres-drill-stale"] = ((f"Postgres's restore drill last passed {last_ok:%Y-%m-%d}." if last_ok else
                                        "Postgres's restore drill has never passed"
                                        + (f" since it was installed {installed:%Y-%m-%d}." if installed else "."))
                                       + " " + logs)
    return out


def incident_of(body, host="proxmox") -> str | None:
    """The incident id in an issue body, when its marker is this host's (no prefix = proxmox)."""
    m = MARK_RE.search(body or "")
    if not m or (m.group(1) or "proxmox") != host:
        return None
    return m.group(2)


def reconcile(gh, open_now: dict[str, str], host="proxmox") -> list[str]:
    """Files, comments on and closes issues so exactly the incidents in open_now are open. gh.open_incidents()
    returns only this host's issues."""
    actions = []
    existing = gh.open_incidents()
    for inc, text in sorted(open_now.items()):
        if inc in existing:
            gh.comment(existing[inc], f"Still happening ({dt.date.today():%Y-%m-%d}): {text}")
            actions.append(f"commented on #{existing[inc]} ({inc})")
        else:
            n = gh.create(title(host, inc), f"{marker(host, inc)}\n{text}\n\nFiled by the backup alert job. "
                                            "It closes this issue itself once the next good result arrives.")
            actions.append(f"opened #{n} ({inc})")
    if "cant-read-status" in open_now:
        return actions   # nothing else can be checked, so nothing else is closed
    for inc, n in sorted(existing.items()):
        if inc not in open_now:
            gh.comment(n, f"Resolved: this is no longer the case ({dt.date.today():%Y-%m-%d}).")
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
    """(the host's night status, drill, read_error): backup-status/<host>.json and drill.json."""
    out = []
    try:
        for key in (f"{host_of(env)}.json", "drill.json"):
            raw = s3_get(env, "backup-status", key)
            try:
                out.append(json.loads(raw) if raw is not None else None)
            except ValueError:
                raise RuntimeError(f"backup-status/{key} isn't JSON") from None
    except Exception as e:  # noqa: BLE001 - any failure here is the cant-read-status incident
        return None, None, str(e) or type(e).__name__
    return out[0], out[1], None


def read_pg_status(env):
    """(postgres-drill.json or None, read_error)."""
    try:
        raw = s3_get(env, "backup-status", "postgres-drill.json")
        return (json.loads(raw) if raw is not None else None), None
    except ValueError:
        return None, "backup-status/postgres-drill.json isn't JSON"
    except Exception as e:  # noqa: BLE001 - any failure here is the cant-read-status incident
        return None, str(e) or type(e).__name__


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
    def __init__(self, token, repo, api="https://api.github.com", label="", host="proxmox"):
        self.token, self.repo, self.api, self.label, self.host = token, repo, api.rstrip("/"), label, host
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
                inc = incident_of(i.get("body"), self.host)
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


def postgres_metrics(pg) -> list[tuple[str, float]]:
    out = []
    pg = pg or {}
    if parse_time(pg.get("last_ok")):
        out.append(("kit_postgres_drill_last_success_timestamp", parse_time(pg["last_ok"]).timestamp()))
    if pg.get("duration_seconds") is not None:
        out.append(("kit_postgres_drill_duration_seconds", pg["duration_seconds"]))
    return out


def export(points, env, now, host="proxmox") -> None:
    endpoint = env.get("OTEL_EXPORTER_OTLP_ENDPOINT")
    if not endpoint:
        for name, value in points:
            print(f"metric {name} {value:g}" if isinstance(value, float) else f"metric {name} {value}")
        return
    ns = str(int(now.timestamp() * 1e9))
    body = {"resourceMetrics": [{
        "resource": {"attributes": [{"key": "service.name", "value": {"stringValue": "kit-usb-backup"}},
                                    {"key": "host", "value": {"stringValue": host}}]},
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
    host = host_of(env)
    proxmox, drill, read_error = read_statuses(env)
    pg, pg_error = (None, None) if read_error else read_pg_status(env)
    gh = None
    if env.get("GITHUB_TOKEN"):
        gh = GitHub(env["GITHUB_TOKEN"], env.get("GITHUB_REPO", "JeffBasso/pcb-design-kit"),
                    env.get("GITHUB_API", "https://api.github.com"), env.get("GITHUB_LABEL", ""), host)
        gh.whoami()
    cfg = Cfg.from_env(env)
    found = incidents(proxmox, drill, now, cfg, read_error, gh.expiry if gh else None, host)
    if pg_error:   # the stick's rows still count; reconcile closes nothing this run
        found["cant-read-status"] = f"The alert job couldn't read backup-status from Garage: {pg_error}"
    elif read_error is None:
        found.update(postgres_incidents(pg, now, cfg))
    for inc, text in sorted(found.items()):
        print(f"{title(host, inc)}: {text}")
    if not found:
        print(f"{HOSTS[host]['title']}: all good")
    try:
        export(metrics(proxmox, drill) + postgres_metrics(pg), env, now, host)
    except Exception as e:  # noqa: BLE001 - the gauges never stop the alerts
        print(f"couldn't push the gauges: {e}", file=sys.stderr)
    if gh is None:
        print("no GitHub token: filed nothing")
        return 0
    for a in reconcile(gh, found, host):
        print(a)
    return 0


if __name__ == "__main__":
    sys.exit(main())
