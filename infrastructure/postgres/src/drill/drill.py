"""Postgres's weekly restore drill: rebuilds the database from its backups into
throwaway CloudNativePG clusters in this namespace, reads the canary rows out of each, and writes the result to
backup-status/postgres-drill.json, which Garage's backup-alerts job turns into an issue when it fails.

One run, in order; every step logs, and the throwaways are deleted whatever happens:
  1. clean up anything a crashed run left (Clusters, PVCs and check pods labelled kit.postgres/drill=true);
  2. stick: if the host's weekly fill of drill-restore (backup-status/drill.json) is fresh and good, restore from it
     and check the newest canary is at most MAX_CANARY_AGE_HOURS older than the stick snapshot;
  3. garage: restore from the live archive (postgres bucket) to its newest point; the newest canary is at most
     MAX_CANARY_AGE_HOURS old; note the two newest canaries c1 < c2;
  4. pitr: restore to a moment between c1 and c2; c1 is there and c2 isn't;
  5. write the result; exit 1 when anything failed.
In a new cluster's first FIRST_WEEKS_DAYS (15) the stick and point-in-time steps may lack the history they need: their
failures are recorded as skipped. The garage step always counts.

--init (the postgres-drill-init Job): writes postgres-drill.json with installed_at when there is none, so "no passing
drill in 8 days" counts from install. Nothing when DRILL_SUSPENDED is true.

The throwaways recover with the plugin (serverName = the source cluster's name) and list no plugin of their own, so
nothing they do writes to a backup path. SQL runs in a short-lived pod on the Postgres image, as drill, over TLS with
verify-full against the throwaway's own CA. Standard library only; the Kubernetes API with the pod's service account.
"""
from __future__ import annotations

import argparse
import dataclasses
import datetime as dt
import hashlib
import hmac
import json
import os
import signal
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

PLUGIN = "barman-cloud.cloudnative-pg.io"
LABEL = "kit.postgres/drill"
SA = Path("/var/run/secrets/kubernetes.io/serviceaccount")
EMPTY_SHA = hashlib.sha256(b"").hexdigest()
UTC = dt.timezone.utc


def log(msg: str) -> None:
    print(f"{dt.datetime.now(UTC):%H:%M:%S} {msg}", flush=True)


def parse_time(s) -> dt.datetime | None:
    if not s:
        return None
    try:
        t = dt.datetime.fromisoformat(str(s).replace("Z", "+00:00"))
    except ValueError:
        return None
    return t if t.tzinfo else t.replace(tzinfo=UTC)


def iso(t: dt.datetime) -> str:
    return t.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def flag(v: str) -> bool:
    """A true/false env value, bare ("true") or named ("stick=true", as the manifests pass it)."""
    return v.rsplit("=", 1)[-1].strip().lower() == "true"


@dataclasses.dataclass
class Cfg:
    namespace: str = "postgres-drill"
    image: str = ""
    storage: str = "10Gi"
    memory_request: str = "512Mi"
    memory_limit: str = "1Gi"
    source: str = "postgres"            # the source cluster's name: the plugin's serverName
    store_stick: str = "drill-restore"  # ObjectStore holding the stick copy
    store_live: str = "postgres-live"   # ObjectStore holding the live archive
    stick: bool = True
    status_bucket: str = "backup-status"
    status_key: str = "postgres-drill.json"
    fill_key: str = "drill.json"
    max_canary_age_hours: float = 25
    stale_fill_days: float = 8
    first_weeks_days: float = 15
    ready_timeout: int = 1800
    database: str = "continuo"

    @classmethod
    def from_env(cls, env) -> "Cfg":
        # A true/false env value comes as "name=true" (DRILL_STICK: "stick=true"): Flux fills ${PG_...} in after
        # kustomize has dropped the quotes, and a bare true would reach Kubernetes as a boolean, which it refuses.
        c = cls()
        for f in dataclasses.fields(cls):
            v = env.get("DRILL_" + f.name.upper())
            if v not in (None, ""):
                setattr(c, f.name, flag(v) if f.type in (bool, "bool") else type(getattr(c, f.name))(v))
        c.image = env.get("DRILL_IMAGE", c.image)
        return c


# ---------- S3 (SigV4, as Garage's backup_alerts.py signs) ----------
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


class S3:
    def __init__(self, env):
        self.endpoint = urllib.parse.urlsplit(env.get("S3_ENDPOINT", "http://garage-s3.garage.svc.cluster.local:3900"))
        self.key, self.secret = env["S3_ACCESS_KEY_ID"], env["S3_SECRET_ACCESS_KEY"]
        self.region = env.get("S3_REGION", "garage")

    def _call(self, method, bucket, key, body=b""):
        path = f"/{bucket}/{key}"
        payload = hashlib.sha256(body).hexdigest() if body else EMPTY_SHA
        extra = {"content-type": "application/json"} if body else {}
        headers = sign_v4(method, self.endpoint.netloc, path, "", extra, payload, self.key, self.secret, self.region,
                          dt.datetime.now(UTC).strftime("%Y%m%dT%H%M%SZ"))
        req = urllib.request.Request(f"{self.endpoint.scheme}://{self.endpoint.netloc}{urllib.parse.quote(path)}",
                                     data=body or None, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return r.read()
        except urllib.error.HTTPError as e:
            if e.code == 404 and method == "GET":
                return None
            raise RuntimeError(f"Garage answered {e.code} for {method} {bucket}/{key}") from None

    def get_json(self, bucket, key):
        raw = self._call("GET", bucket, key)
        if raw is None:
            return None
        try:
            return json.loads(raw)
        except ValueError:
            raise RuntimeError(f"{bucket}/{key} isn't JSON") from None

    def put_json(self, bucket, key, data):
        self._call("PUT", bucket, key, json.dumps(data, indent=2, sort_keys=True).encode())


# ---------- Kubernetes ----------
class Kube:
    def __init__(self, cfg: Cfg, env):
        host, port = env["KUBERNETES_SERVICE_HOST"], env.get("KUBERNETES_SERVICE_PORT", "443")
        self.api = f"https://{host}:{port}"
        self.token = (SA / "token").read_text().strip()
        self.ctx = ssl.create_default_context(cafile=str(SA / "ca.crt"))
        self.cfg, self.ns = cfg, cfg.namespace
        self.job = env.get("JOB_NAME", "")
        self.checks = 0

    def call(self, method, path, body=None, raw=False):
        req = urllib.request.Request(self.api + path, method=method,
                                     data=json.dumps(body).encode() if body is not None else None,
                                     headers={"Authorization": f"Bearer {self.token}",
                                              "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, context=self.ctx, timeout=60) as r:
                data = r.read()
                return r.status, (data.decode(errors="replace") if raw else json.loads(data or b"{}"))
        except urllib.error.HTTPError as e:
            return e.code, ("" if raw else {})

    def _clusters(self):
        return f"/apis/postgresql.cnpg.io/v1/namespaces/{self.ns}/clusters"

    # what the drill needs
    def scheduled_for(self) -> str | None:
        if not self.job:
            return None
        code, job = self.call("GET", f"/apis/batch/v1/namespaces/{self.ns}/jobs/{self.job}")
        if code != 200:
            return None
        return job.get("metadata", {}).get("annotations", {}).get("batch.kubernetes.io/cronjob-scheduled-timestamp")

    def clean_up(self) -> list[str]:
        gone = []
        sel = urllib.parse.quote(f"{LABEL}=true")
        for path, kind in ((self._clusters(), "cluster"), (f"/api/v1/namespaces/{self.ns}/pods", "pod"),
                           (f"/api/v1/namespaces/{self.ns}/persistentvolumeclaims", "pvc")):
            code, items = self.call("GET", f"{path}?labelSelector={sel}")
            for it in (items.get("items", []) if code == 200 else []):
                name = it["metadata"]["name"]
                self.call("DELETE", f"{path}/{name}")
                gone.append(f"{kind}/{name}")
        # One throwaway at a time, for memory: wait until the clusters and their volumes are gone.
        deadline = time.monotonic() + 300
        while time.monotonic() < deadline:
            left = 0
            for path in (self._clusters(), f"/api/v1/namespaces/{self.ns}/persistentvolumeclaims"):
                code, items = self.call("GET", f"{path}?labelSelector={sel}")
                left += len(items.get("items", [])) if code == 200 else 0
            if not left:
                break
            time.sleep(5)
        return gone

    def create_cluster(self, manifest: dict) -> None:
        code, _ = self.call("POST", self._clusters(), manifest)
        if code not in (200, 201):
            raise RuntimeError(f"creating cluster {manifest['metadata']['name']}: HTTP {code}")

    def wait_ready(self, name: str, timeout: int) -> str | None:
        """None once ready, else why not."""
        deadline = time.monotonic() + timeout
        sel = urllib.parse.quote(f"cnpg.io/cluster={name}")
        phase = "no status"
        while time.monotonic() < deadline:
            code, c = self.call("GET", f"{self._clusters()}/{name}")
            st = c.get("status", {}) if code == 200 else {}
            phase = st.get("phase", "no status")
            if st.get("readyInstances", 0) >= 1 and phase == "Cluster in healthy state":
                return None
            code, jobs = self.call("GET", f"/apis/batch/v1/namespaces/{self.ns}/jobs?labelSelector={sel}")
            for j in (jobs.get("items", []) if code == 200 else []):
                for cond in j.get("status", {}).get("conditions", []):
                    if cond.get("type") == "Failed" and cond.get("status") == "True":
                        return f"its {j['metadata']['name']} job failed: {cond.get('message') or cond.get('reason')}"
            time.sleep(10)
        return f"not ready after {timeout} s ({phase})"

    def sql(self, cluster: str, query: str) -> str:
        """Runs query in a check pod as drill, verify-full against the throwaway's CA; returns psql's -At output."""
        self.checks += 1   # unique even when two checks start in the same second (a deleted pod's name is busy a while)
        name = f"{cluster}-check-{int(time.time())}-{self.checks}"
        pod = {
            "apiVersion": "v1", "kind": "Pod",
            "metadata": {"name": name, "namespace": self.ns, "labels": {LABEL: "true"}},
            "spec": {
                "restartPolicy": "Never", "automountServiceAccountToken": False,
                "securityContext": {"runAsNonRoot": True, "runAsUser": 26, "runAsGroup": 26,
                                    "seccompProfile": {"type": "RuntimeDefault"}},
                "containers": [{
                    "name": "psql", "image": self.cfg.image,
                    "command": ["psql", "-X", "-At", "-F", "|", "-v", "ON_ERROR_STOP=1", "-c", query],
                    "env": [{"name": "PGHOST", "value": f"{cluster}-rw.{self.ns}.svc"},
                            {"name": "PGDATABASE", "value": self.cfg.database},
                            {"name": "PGSSLMODE", "value": "verify-full"},
                            {"name": "PGSSLROOTCERT", "value": "/ca/ca.crt"},
                            {"name": "PGCONNECT_TIMEOUT", "value": "10"},
                            {"name": "PGUSER", "valueFrom": {"secretKeyRef": {"name": "postgres-drill", "key": "username"}}},
                            {"name": "PGPASSWORD", "valueFrom": {"secretKeyRef": {"name": "postgres-drill", "key": "password"}}}],
                    "securityContext": {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
                                        "capabilities": {"drop": ["ALL"]}},
                    "resources": {"requests": {"cpu": "10m", "memory": "16Mi"}, "limits": {"memory": "64Mi"}},
                    "volumeMounts": [{"name": "ca", "mountPath": "/ca", "readOnly": True}]}],
                "volumes": [{"name": "ca", "secret": {"secretName": f"{cluster}-ca",
                                                      "items": [{"key": "ca.crt", "path": "ca.crt"}]}}]}}
        code, _ = self.call("POST", f"/api/v1/namespaces/{self.ns}/pods", pod)
        if code not in (200, 201):
            raise RuntimeError(f"starting the check pod: HTTP {code}")
        try:
            phase = ""
            for _ in range(60):
                code, p = self.call("GET", f"/api/v1/namespaces/{self.ns}/pods/{name}")
                phase = p.get("status", {}).get("phase", "") if code == 200 else ""
                if phase in ("Succeeded", "Failed"):
                    break
                time.sleep(3)
            _, out = self.call("GET", f"/api/v1/namespaces/{self.ns}/pods/{name}/log", raw=True)
            if phase != "Succeeded":
                raise RuntimeError(f"the check against {cluster} ended '{phase or 'still running'}': {out.strip()[-300:]}")
            return out.strip()
        finally:
            self.call("DELETE", f"/api/v1/namespaces/{self.ns}/pods/{name}")


# ---------- the drill ----------
def throwaway(cfg: Cfg, name: str, store: str, target_time: str | None = None) -> dict:
    recovery = {"source": "origin", "database": cfg.database, "owner": "app"}
    if target_time:
        recovery["recoveryTarget"] = {"targetTime": target_time}
    return {
        "apiVersion": "postgresql.cnpg.io/v1", "kind": "Cluster",
        "metadata": {"name": name, "namespace": cfg.namespace, "labels": {LABEL: "true"}},
        "spec": {
            "instances": 1, "imageName": cfg.image, "enableSuperuserAccess": False,
            "inheritedMetadata": {"labels": {LABEL: "true",
                                             # In a Longhorn group no recurring job runs: never snapshotted or backed up.
                                             "recurring-job.longhorn.io/source": "enabled",
                                             "recurring-job-group.longhorn.io/postgres-drill": "enabled"}},
            "storage": {"size": cfg.storage, "storageClass": "longhorn"},
            "resources": {"requests": {"memory": cfg.memory_request, "cpu": "100m"},
                          "limits": {"memory": cfg.memory_limit}},
            "postgresql": {"parameters": {"shared_buffers": "128MB"}, "pg_hba": ["hostnossl all all all reject"]},
            "bootstrap": {"recovery": recovery},
            # No spec.plugins: the throwaway archives nothing, so it never writes to a backup path.
            "externalClusters": [{"name": "origin", "plugin": {
                "name": PLUGIN, "parameters": {"barmanObjectName": store, "serverName": cfg.source}}}]}}


NEWEST = "SELECT coalesce(extract(epoch FROM max(written_at))::bigint::text, '') FROM kit_drill.canary"
TWO_NEWEST = "SELECT id, extract(epoch FROM written_at) FROM kit_drill.canary ORDER BY written_at DESC, id DESC LIMIT 2"


class Drill:
    def __init__(self, cfg: Cfg, kube, s3, now=lambda: dt.datetime.now(UTC)):
        self.cfg, self.kube, self.s3, self.now = cfg, kube, s3, now
        self.failures: list[str] = []
        self.steps: dict[str, str] = {}
        self.timings: dict[str, int] = {}
        self.installed_at: dt.datetime | None = None

    def _young(self) -> bool:
        """Still within the first weeks, when a step may lack its history."""
        return self.installed_at is not None and \
            self.now() - self.installed_at < dt.timedelta(days=self.cfg.first_weeks_days)

    def _fail(self, step: str, what: str, needs_history: bool = False) -> None:
        if needs_history and self._young():
            self.steps[step] = f"skipped: not enough history ({what})"
            log(f"{step}: skipped, not enough history yet ({what})")
        else:
            self.steps[step] = "failed"
            self.failures.append(f"{step}: {what}")
            log(f"{step}: FAILED: {what}")

    def _restore(self, step: str, store: str, target: str | None = None) -> str | None:
        """Makes the throwaway and waits; None once ready, else why not."""
        name = f"drill-{step}"
        log(f"{step}: restoring {name} from ObjectStore {store}" + (f" to {target}" if target else ""))
        t0 = time.monotonic()
        self.kube.create_cluster(throwaway(self.cfg, name, store, target))
        why = self.kube.wait_ready(name, self.cfg.ready_timeout)
        self.timings[f"{step}_restore_seconds"] = int(time.monotonic() - t0)
        return why

    def _newest(self, step: str) -> dt.datetime | None:
        out = self.kube.sql(f"drill-{step}", NEWEST).strip()
        return dt.datetime.fromtimestamp(int(out), UTC) if out else None

    def stick(self) -> None:
        fill = self.s3.get_json(self.cfg.status_bucket, self.cfg.fill_key) or {}
        ran, snap = parse_time(fill.get("ran_at")), parse_time(fill.get("snapshot_time"))
        if fill.get("drill_result") != "ok" or ran is None or snap is None or \
                self.now() - ran > dt.timedelta(days=self.cfg.stale_fill_days):
            self._fail("stick", "no fresh copy")
            return
        log(f"stick: the host filled drill-restore {iso(ran)} from the snapshot of {iso(snap)}")
        why = self._restore("stick", self.cfg.store_stick)
        if why:
            self._fail("stick", f"restore didn't come up ({why})", needs_history=True)
        else:
            newest = self._newest("stick")
            if newest is None or snap - newest > dt.timedelta(hours=self.cfg.max_canary_age_hours):
                self._fail("stick", "canary too old" + (f" (newest {iso(newest)})" if newest else " (no rows)"),
                           needs_history=True)
            else:
                self.steps["stick"] = "ok"
                log(f"stick: ok, newest canary {iso(newest)}")
        self.kube.clean_up()

    def garage(self) -> tuple[tuple[int, float], tuple[int, float]] | None:
        """The two newest canaries (c1 older, c2 newer) when the restore is good and has two."""
        why = self._restore("garage", self.cfg.store_live)
        pair = None
        if why:
            self._fail("garage", f"restore didn't come up ({why})")
        else:
            newest = self._newest("garage")
            if newest is None or self.now() - newest > dt.timedelta(hours=self.cfg.max_canary_age_hours):
                self._fail("garage", "canary too old" + (f" (newest {iso(newest)})" if newest else " (no rows)"))
            else:
                self.steps["garage"] = "ok"
                log(f"garage: ok, newest canary {iso(newest)}")
            rows = [line.split("|") for line in self.kube.sql("drill-garage", TWO_NEWEST).splitlines() if line]
            if len(rows) == 2:
                c2, c1 = (int(rows[0][0]), float(rows[0][1])), (int(rows[1][0]), float(rows[1][1]))
                pair = (c1, c2)
        self.kube.clean_up()
        return pair

    def pitr(self, pair) -> None:
        if pair is None:
            self._fail("pitr", "fewer than two canaries to restore between", needs_history=True)
            return
        (id1, t1), (id2, t2) = pair
        # A minute before c2, or halfway when they are closer than two minutes (a test); always after c1.
        target = t2 - 60 if t2 - t1 > 120 else (t1 + t2) / 2
        target_s = dt.datetime.fromtimestamp(target, UTC).isoformat(timespec="microseconds")   # RFC 3339
        why = self._restore("pitr", self.cfg.store_live, target_s)
        if why:
            self._fail("pitr", f"restore didn't come up ({why})", needs_history=True)
        else:
            out = self.kube.sql("drill-pitr", f"SELECT count(*) FILTER (WHERE id = {id1}), "
                                              f"count(*) FILTER (WHERE id = {id2}) FROM kit_drill.canary")
            if out.strip() == "1|0":
                self.steps["pitr"] = "ok"
                log(f"pitr: ok, canary {id1} there and {id2} not, at {target_s}")
            else:
                self._fail("pitr", f"wrong rows (c1 {id1}, c2 {id2}, found '{out.strip()}' at {target_s})")
        self.kube.clean_up()

    def run(self) -> dict:
        start = self.now()
        t0 = time.monotonic()
        prev = {}
        try:
            prev = self.s3.get_json(self.cfg.status_bucket, self.cfg.status_key) or {}
        except Exception as e:  # noqa: BLE001 - an unreadable status mustn't stop the drill
            log(f"couldn't read the last status: {e}")
        self.installed_at = parse_time(prev.get("installed_at"))
        scheduled = self.kube.scheduled_for() or iso(start)
        log(f"drill scheduled for {scheduled}; installed {prev.get('installed_at') or 'unknown'}")
        try:
            left = self.kube.clean_up()
            if left:
                log(f"cleaned up a crashed run's {', '.join(left)}")
            if self.cfg.stick:
                self.stick()
            else:
                self.steps["stick"] = "off"
            self.pitr(self.garage())
        except Exception as e:  # noqa: BLE001 - any error is a failed drill, never a silent one
            self.failures.append(f"error: {e}")
            log(f"ERROR: {e}")
        finally:
            try:
                self.kube.clean_up()
            except Exception as e:  # noqa: BLE001
                log(f"clean-up failed: {e}")
        result = "failed" if self.failures else "ok"
        status = {"installed_at": prev.get("installed_at"), "ran_at": iso(self.now()), "scheduled_for": scheduled,
                  "result": result, "failures": self.failures, "steps": self.steps, "timings": self.timings,
                  "duration_seconds": int(time.monotonic() - t0),
                  "last_ok": iso(self.now()) if result == "ok" else prev.get("last_ok")}
        self.s3.put_json(self.cfg.status_bucket, self.cfg.status_key, status)
        log(f"drill {result}" + (": " + "; ".join(self.failures) if self.failures else ""))
        return status


def init(cfg: Cfg, s3, env, now=lambda: dt.datetime.now(UTC)) -> str:
    if flag(env.get("DRILL_SUSPENDED", "false")):
        return "the drill is suspended here: no status written"
    if s3.get_json(cfg.status_bucket, cfg.status_key) is not None:
        return f"{cfg.status_bucket}/{cfg.status_key} already there, left as it is"
    s3.put_json(cfg.status_bucket, cfg.status_key, {"installed_at": iso(now()), "result": "pending"})
    return f"wrote {cfg.status_bucket}/{cfg.status_key} with installed_at"


def main(argv=None, env=None) -> int:
    env = os.environ if env is None else env
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--init", action="store_true")
    a = p.parse_args(argv)
    cfg = Cfg.from_env(env)
    s3 = S3(env)
    if a.init:
        log(init(cfg, s3, env))
        return 0
    # The CronJob's deadline sends SIGTERM first: turn it into an exception so the clean-up and the status still run.
    signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(RuntimeError("stopped by its deadline")))
    status = Drill(cfg, Kube(cfg, env), s3).run()
    return 0 if status["result"] == "ok" else 1


if __name__ == "__main__":
    sys.exit(main())
