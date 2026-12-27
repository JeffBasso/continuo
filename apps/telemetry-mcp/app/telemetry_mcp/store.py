"""Every query on the telemetry store (SigNoz v0.154's tables in ClickHouse), and the client that runs them.

The SQL is written here and nowhere else. What a caller says, field names included, goes to ClickHouse as a bound
parameter beside the SQL, never in it. The account is read-only with its limits set on the server, so a request may
carry parameters and no settings. ClickHouse's own error text is never passed on.

Text that came from telemetry leaves here on one line and cut (reply.clean); it's still untrusted.
"""
import json
import math
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter
from contextlib import contextmanager
from dataclasses import dataclass, field
from http.client import HTTPException

from .reply import DAY, Refused, Window, clean

AT_ONCE = 2                         # the account's own limit
MAX_ANSWER = 4 * 1024 * 1024        # bytes of one answer held in memory
MAX_TEXT = 1000                     # characters of one value from a caller
MAX_FILTERS, MAX_SAMPLES, MAX_SPANS, MAX_NAMES = 10, 5, 500, 500
HOUR = 3_600_000
OPS = ("=", "!=", "contains", ">", "<")

_NARROW = "Narrow the window or add a filter."
_CODES = {159: f"The query took too long. {_NARROW}", 160: f"The query would take too long. {_NARROW}",
          241: f"The query needed too much memory. {_NARROW}", 158: f"The query reads too many rows. {_NARROW}",
          396: f"The query gives too many rows. {_NARROW}",
          202: "The telemetry store is busy. Try again in a moment.",
          516: "The telemetry store refused this service's own sign-in.",
          497: "This service's account may not read that."}
_ESCAPES = str.maketrans({"\\": "\\\\", "\t": "\\t", "\n": "\\n", "\r": "\\r", "\0": "\\0", "\b": "\\b", "\f": "\\f"})


def _lit(text: str) -> str:
    """One of this file's own constants as a string in SQL."""
    return "'" + text.replace("\\", "\\\\").replace("'", "\\'") + "'"


# ---------- what the SQL is made of ----------
# The level a line gives itself, by the way it's written: JSON or logfmt, klog (E0806 ...), or a word in capitals near
# the start. A platform component's record has no level of its own in the store, only its text.
LEVEL_PATTERNS = (r'(?:"level"\s*:\s*"|\blevel="?)([A-Za-z]+)', r"^([IWEF])[0-9]{4} ",
                  r"^[^{]{0,60}?\b(TRACE|DEBUG|DBG|INFO|INF|WARN|WARNING|WRN|ERROR|ERR|FATAL|PANIC|CRITICAL)\b")
# How this cluster's own job scripts say that something failed.
SCRIPT_FAILED = (r"^(?:[0-9:]{8} )?(?:[A-Za-z][^:]{0,60}: (?:FAILED|failed|copy failed|no copy|nearly full|drill failed"
                 r"|no drill|missing|can't read status|restore drill failed|no passing drill)\b"
                 r"|drill failed\b|clean-up failed\b)")
ANSI = r"\x1b\[[0-9;]*m"
_LEVELS = {"ERR": "ERROR", "E": "ERROR", "F": "FATAL", "WARNING": "WARN", "WRN": "WARN", "W": "WARN", "INF": "INFO",
           "I": "INFO", "DBG": "DEBUG"}
_BAD = "('ERROR', 'FATAL', 'PANIC', 'CRITICAL')"
BACKUP_NAMESPACES = ("garage", "postgres", "postgres-drill", "cnpg-system", "longhorn-system")

_PLAIN = f"replaceRegexpAll(body, {_lit(ANSI)}, '')"
_RAW_LEVEL = ("upper(multiIf(severity_text != '', CAST(severity_text AS String), "
              "attributes_string['severity'] != '', attributes_string['severity'], "
              "attributes_string['level'] != '', attributes_string['level'], "
              + ", ".join(f"match({_PLAIN}, {_lit(p)}), extract({_PLAIN}, {_lit(p)})" for p in LEVEL_PATTERNS) + ", ''))")
LVL = (f"transform({_RAW_LEVEL}, [{', '.join(map(_lit, _LEVELS))}], [{', '.join(map(_lit, _LEVELS.values()))}], "
       f"{_RAW_LEVEL})")
# A JSON line is its message and its error; any other line is itself, without the time it starts with.
TXT = ("multiIf(JSONExtractString(body, 'msg') != '', concat(JSONExtractString(body, 'msg'), "
       "if(JSONExtractString(body, 'error') = '', '', concat(': ', JSONExtractString(body, 'error')))), "
       "JSONExtractString(body, 'message') != '', JSONExtractString(body, 'message'), "
       f"replaceRegexpOne({_PLAIN}, {_lit(r'^[0-9][0-9TZ:., /+-]{7,}')}, ''))")
# The same line with its numbers and ids taken out, so a thousand of them are one group.
WHAT = f"replaceRegexpAll(substringUTF8({TXT}, 1, 160), {_lit('[0-9a-f]*[0-9][0-9a-f]*')}, '#')"


def _first(column: str, keys) -> str:
    return "multiIf(" + ", ".join(f"{column}[{_lit(k)}] != '', {column}[{_lit(k)}]" for k in keys) + ", '')"


# A platform component has no service name, so it goes by its workload.
_SERVICE_KEYS = ("service.name", "k8s.deployment.name", "k8s.statefulset.name", "k8s.daemonset.name",
                 "k8s.cronjob.name", "k8s.job.name", "k8s.container.name", "k8s.pod.name")
SVC = _first("resources_string", _SERVICE_KEYS)
NS = ("if(resources_string['k8s.namespace.name'] != '', resources_string['k8s.namespace.name'], "
      "attributes_string['k8s.namespace.name'])")
STATUS = ("if(response_status_code NOT IN ('', '0'), CAST(response_status_code AS String), "
          "toString(attributes_number['http.response.status_code']))")
MS = "duration_nano / 1e6"
OBJ, KIND = "resources_string['k8s.object.name']", "resources_string['k8s.object.kind']"
EVENT = "resources_string['kit.source'] = 'k8s-events'"
FLUX = "JSONExtractString(body, 'controllerKind')"

_BUCKETS = "ts_bucket_start >= {from_s:UInt64} AND ts_bucket_start <= {to_s:UInt64}"
LOGS = (f"signoz_logs.distributed_logs_v2 WHERE {_BUCKETS} "
        "AND timestamp >= {from_ns:UInt64} AND timestamp <= {to_ns:UInt64}")
SPANS = (f"signoz_traces.distributed_signoz_index_v3 WHERE {_BUCKETS} "
         "AND timestamp >= fromUnixTimestamp64Milli({from_ms:Int64}) "
         "AND timestamp <= fromUnixTimestamp64Milli({to_ms:Int64})")
_LOG_TIMES = "intDiv(min(timestamp), 1000000) AS first_ms, intDiv(max(timestamp), 1000000) AS last_ms"
_SPAN_TIMES = "toUnixTimestamp64Milli(min(timestamp)) AS first_ms, toUnixTimestamp64Milli(max(timestamp)) AS last_ms"


def _log_window(start_ms: int, end_ms: int) -> dict:
    # A record's bucket is the half hour it's in, so the first one can start 30 minutes before the window.
    return {"from_s": max(0, start_ms // 1000 - 1800), "to_s": end_ms // 1000,
            "from_ns": max(0, start_ms) * 1_000_000, "to_ns": end_ms * 1_000_000}


def _span_window(start_ms: int, end_ms: int) -> dict:
    return {"from_s": max(0, start_ms // 1000 - 1800), "to_s": end_ms // 1000,
            "from_ms": max(0, start_ms), "to_ms": end_ms}


def _window(signal: str, w: Window) -> dict:
    return (_log_window if signal == "logs" else _span_window)(w.start_ms, w.end_ms)


# ---------- what a caller may say ----------
def _text(value, what: str) -> str:
    if not isinstance(value, str) or not value.strip() or len(value) > MAX_TEXT:
        raise Refused(f"{what} is a text of 1 to {MAX_TEXT} characters.")
    return value


_ALIASES = {"service.name": "service", "k8s.namespace.name": "namespace", "pod": "k8s.pod.name",
            "container": "k8s.container.name", "deployment": "k8s.deployment.name"}
_COLUMNS = {
    "logs": {"service": SVC, "namespace": NS, "severity": LVL, "severity_text": LVL, "level": LVL, "body": "body",
             "trace_id": "trace_id", "span_id": "span_id"},
    "traces": {"service": SVC, "namespace": NS, "name": "name", "kind": "kind_string", "status": STATUS,
               "http.response.status_code": STATUS, "error": "if(has_error, 'true', 'false')",
               "duration_ms": f"toString({MS})", "trace_id": "toString(trace_id)", "span_id": "span_id"}}


def _field(signal: str, name: str, p: str) -> tuple[str, dict]:
    """The SQL for a field's value as text, and the parameter that names it when it isn't a column."""
    key = "{" + p + ":String}"
    if signal == "metrics":
        own = f"JSONExtractString(labels, {key})"
        if name == "service":
            return f"if({own} != '', {own}, JSONExtractString(labels, 'service.name'))", {p: name}
        if name in ("namespace", "pod", "container", "deployment"):
            return f"if({own} != '', {own}, JSONExtractString(labels, {_lit(f'k8s.{name}.name')}))", {p: name}
        return own, {p: name}
    name = _ALIASES.get(name, name)
    if name in _COLUMNS[signal]:
        return _COLUMNS[signal][name], {}
    return (f"multiIf(mapContains(resources_string, {key}), resources_string[{key}], "
            f"mapContains(attributes_string, {key}), attributes_string[{key}], "
            f"mapContains(attributes_number, {key}), toString(attributes_number[{key}]), "
            f"mapContains(attributes_bool, {key}), toString(attributes_bool[{key}]), '')"), {p: name}


def _filters(signal: str, filters) -> tuple[str, dict]:
    """The filters as ` AND ...`, and their parameters."""
    if filters is None:
        filters = []
    if not isinstance(filters, list) or len(filters) > MAX_FILTERS:
        raise Refused(f"filters is a list of at most {MAX_FILTERS}.")
    sql, params = "", {}
    for i, f in enumerate(filters):
        if not isinstance(f, dict) or set(f) != {"field", "op", "value"}:
            raise Refused("A filter has exactly a field, an op and a value.")
        op, value = f["op"], f["value"]
        if not isinstance(op, str) or op not in OPS:
            raise Refused(f"A filter's op is one of {' '.join(OPS)}")
        name = _text(f["field"], "A filter's field")
        expr, more = _field(signal, name, f"f{i}")
        params.update(more)
        if op in "<>":
            try:
                number = float(value) if isinstance(value, (int, float, str)) else math.nan
            except (ValueError, OverflowError):
                number = math.nan
            if not math.isfinite(number):
                raise Refused(f"A filter with {op} needs a number as its value.")
            sql += f" AND toFloat64OrNull({expr}) {op} " + "{v" + str(i) + ":Float64}"
            params[f"v{i}"] = number
            continue
        if isinstance(value, bool):
            value = "true" if value else "false"
        elif isinstance(value, (int, float)):
            value = f"{value:.0f}" if isinstance(value, float) and value.is_integer() else str(value)
        value = _text(value, "A filter's value")
        if signal == "logs" and expr is LVL and op != "contains":
            value = _LEVELS.get(value.upper(), value.upper())
        bound = "{v" + str(i) + ":String}"
        sql += f" AND positionCaseInsensitiveUTF8({expr}, {bound}) > 0" if op == "contains" else \
            f" AND {expr} {op} {bound}"
        params[f"v{i}"] = value
    return sql, params


# ---------- what an error is ----------
@dataclass
class ErrorGroup:
    source: str                 # trace, log or event
    service: str
    namespace: str
    what: str
    error_type: str
    count: int
    first_ms: int
    last_ms: int
    sample: str
    trace_ids: list[str] = field(default_factory=list)
    labels: dict = field(default_factory=dict)


_REASONS = {
    "reconcile_failed": ("ReconciliationFailed", "DependencyNotReady", "BuildFailed", "PruneFailed"),
    "health_check_failed": ("HealthCheckFailed",),
    "source_not_ready": ("ArtifactFailed", "GitOperationFailed", "ChartPullFailed", "IndexationFailed",
                         "AuthenticationFailed", "VerificationError", "OCIArtifactPullFailed",
                         "OCIArtifactLayerOperationFailed", "BucketOperationFailed", "StorageOperationFailed",
                         "SourceUnavailable", "NoSourceArtifact", "URLInvalid", "FetchFailed"),
    "helm_upgrade_failed": ("UpgradeFailed", "InstallFailed", "TestFailed", "RollbackFailed", "UninstallFailed"),
    "crash_loop": ("BackOff", "CrashLoopBackOff", "Failed"),
    "oom_killed": ("OOMKilling", "OOMKilled", "SystemOOM"),
    "image_pull": ("ErrImagePull", "ImagePullBackOff", "ErrImageNeverPull", "InspectFailed"),
    "probe_failed": ("Unhealthy", "ProbeWarning"),
    "evicted": ("Evicted", "EvictionThresholdMet"),
}
_BY_REASON = {reason: kind for kind, reasons in _REASONS.items() for reason in reasons}
_BY_FLUX_KIND = {"Kustomization": "reconcile_failed", "HelmRelease": "helm_upgrade_failed",
                 **dict.fromkeys(("GitRepository", "HelmRepository", "HelmChart", "OCIRepository", "Bucket",
                                  "ExternalArtifact"), "source_not_ready")}
_HEALTH = re.compile(r"health ?check", re.I)
_PULL = re.compile(r"pull|\bimage\b", re.I)
_TIMEOUT = re.compile(r"time?d?[ _-]?out|deadline", re.I)
# What a line about backups names; the first that fits. A stick that's full or a stale drill also says "copy".
_BACKUP = [(kind, re.compile(words, re.I)) for kind, words in (
    ("volume_full", r"nearly full|no space left|disk full|volume (?:is )?full|insufficient storage"),
    ("wal_archive_stalled", r"\bwal\b|wal-archive|archive_command|archiv(?:e|ing) .*segment"),
    ("drill_failed", r"drill"),
    ("stick_copy_stale", r"^stick\b[^:]*: (?:no copy|missing)|no fresh copy"),
    ("backup_failed", r"backup|snapshot|copy failed"))]


def _backup_type(words: str) -> str:
    return next((kind for kind, pattern in _BACKUP if pattern.search(words)), "")


def _flux_type(kind: str, text: str) -> str:
    return "health_check_failed" if kind == "Kustomization" and _HEALTH.search(text) else _BY_FLUX_KIND[kind]


def _event_type(f: dict) -> str:
    reason, text, kind = f["reason"], f["text"], f["kind"]
    if reason in ("BackOff", "Failed") and _PULL.search(text):
        return "image_pull"
    if reason in _BY_REASON:
        return _BY_REASON[reason]
    if kind in _BY_FLUX_KIND:
        return _flux_type(kind, text)
    if f["namespace"] in BACKUP_NAMESPACES and (found := _backup_type(f"{text} {reason} {f['name']}")):
        return found
    words = re.sub(r"[^A-Za-z0-9]+", "_", re.sub(r"(?<=[a-z0-9])(?=[A-Z])", "_", reason)).strip("_").lower()
    return words[:64] or "unknown"


def error_type(source: str, fields: dict) -> str:
    """The error types the templates' manifests use.

    `fields` has any of: `status`, `error_type`, `has_error` (spans and an app's lines), `namespace`, `text`, `logger`,
    `sqlstate`, `kind`, `name`, `reason`. An event of a reason no manifest knows gets its own, in snake case.
    """
    if source not in ("trace", "log", "event"):
        raise Refused("An error comes from a trace, a log or an event.")
    f = {k: "" if fields.get(k) is None else str(fields[k])
         for k in ("status", "error_type", "namespace", "text", "logger", "sqlstate", "kind", "name", "reason")}
    if source == "event":
        return _event_type(f)
    if source == "log":
        if f["kind"] in _BY_FLUX_KIND:
            return _flux_type(f["kind"], f["text"])
        if f["namespace"] in BACKUP_NAMESPACES:
            if f["sqlstate"] == "53100":            # Postgres's disk_full
                return "volume_full"
            if found := _backup_type(f"{f['text']} {f['logger']}"):
                return found
    if _TIMEOUT.search(f["error_type"]):
        return "timeout"
    if re.fullmatch(r"5[0-9][0-9]", f["status"]):
        return "http_5xx"
    return "latency" if fields.get("has_error") is False and not f["error_type"] else "exception"


def _component(namespace: str, text: str) -> str:
    """Which of backup-restore-failure's components a line is about."""
    if re.match(r"stick\b", text):
        return "stick"
    return {"garage": "garage", "longhorn-system": "longhorn"}.get(namespace, "postgres")


# ---------- the client and the queries ----------
class Store:
    """ClickHouse over HTTP, as the read-only account. Every method's failure is a Refused that's safe to show.

    `password` is the password, or a function that reads it, so a new one needs no restart.
    """

    def __init__(self, url: str, user: str, password, timeout_s: float = 12):
        self._url, self._user, self.password, self._timeout_s = url.rstrip("/") + "/", user, password, timeout_s
        self._places = threading.BoundedSemaphore(AT_ONCE)
        self._open = urllib.request.build_opener(urllib.request.ProxyHandler({})).open

    @contextmanager
    def _place(self, end: float):
        if not self._places.acquire(timeout=max(0, end - time.monotonic())):
            raise Refused(_CODES[202])
        try:
            yield
        finally:
            self._places.release()

    def query(self, sql: str, **params) -> list[dict]:
        """The rows of one of this file's queries. A 64-bit number sent as text comes back as a number."""
        end = time.monotonic() + self._timeout_s
        with self._place(end):
            raw = self._ask(sql, params, end)
        try:
            answer = json.loads(raw.decode("utf-8", "replace"))
            rows = answer["data"]
            whole = [c["name"] for c in answer.get("meta", ()) if "Int" in c["type"] and "(" not in
                     c["type"].removeprefix("Nullable(")]
            for row in rows:
                for name in whole:
                    if isinstance(row.get(name), str):
                        row[name] = int(row[name])
            return list(rows)
        except (ValueError, LookupError, TypeError, AttributeError):
            # ClickHouse can fail after it started to answer; its error is then the end of the body.
            m = re.search(rb"Code: ([0-9]+)", raw[-4096:])
            raise self._refusal(m and m[1]) from None

    @staticmethod
    def _refusal(code) -> Refused:
        try:
            code = int(code or 0)
        except ValueError:
            code = 0
        return Refused(_CODES.get(code, "The telemetry store couldn't answer that query."))

    def _ask(self, sql: str, params: dict, end: float) -> bytes:
        # ClickHouse reads a parameter as a field of a tab-separated file, so these characters are escaped.
        bound = urllib.parse.urlencode({f"param_{k}": str(v).translate(_ESCAPES) for k, v in params.items()},
                                       errors="replace")
        try:
            password = self.password() if callable(self.password) else self.password
        except OSError:
            raise Refused("The telemetry store's password isn't there yet.") from None
        headers = {"X-ClickHouse-User": self._user, "X-ClickHouse-Key": password, "Content-Type": "text/plain"}
        request = urllib.request.Request(f"{self._url}?{bound}", f"{sql} FORMAT JSON".encode(), headers, method="POST")
        try:
            with self._open(request, timeout=max(0.1, end - time.monotonic())) as r:
                raw = bytearray()
                while chunk := r.read1(65536):
                    raw += chunk
                    if len(raw) > MAX_ANSWER:
                        raise Refused(f"The answer is too big. {_NARROW}")
                    if time.monotonic() > end:
                        raise TimeoutError
                return bytes(raw)
        except urllib.error.HTTPError as e:
            with e:
                raise self._refusal(e.headers.get("X-ClickHouse-Exception-Code")) from None
        except (OSError, HTTPException, ValueError) as e:     # ValueError: a password that can't be a header
            if isinstance(e, TimeoutError) or isinstance(getattr(e, "reason", None), TimeoutError):
                raise Refused(_CODES[159]) from None
            raise Refused("The telemetry store can't be reached. It may be restarting; try again in a minute.") from None

    # ---------- errors ----------
    def errors(self, w: Window, service: str | None = None, namespace: str | None = None) -> list[ErrorGroup]:
        """Failed spans, error lines and warning events in groups, the most frequent first."""
        only, named = "", {}
        if service is not None:
            only, named["service"] = only + f" AND {SVC} = {{service:String}}", _text(service, "service")
        if namespace is not None:
            only, named["namespace"] = only + f" AND {NS} = {{namespace:String}}", _text(namespace, "namespace")
        found = self._failed_spans(w, only, named) + self._error_lines(w, only, named) + self._warnings(w, named)
        return sorted(found, key=lambda g: (-g.count, -g.last_ms))

    def _failed_spans(self, w, only, named) -> list[ErrorGroup]:
        rows = self.query(
            f"SELECT {SVC} AS svc, {NS} AS ns, name AS span_name, {STATUS} AS status, "
            "attributes_string['error.type'] AS etype, attributes_string['http.route'] AS route, count() AS n, "
            f"{_SPAN_TIMES}, groupUniqArray(3)(toString(trace_id)) AS tids "
            f"FROM {SPANS} AND has_error{only} "
            "GROUP BY svc, ns, span_name, status, etype, route ORDER BY n DESC LIMIT 100",
            **_span_window(w.start_ms, w.end_ms), **named)
        groups = []
        for r in rows:
            status = "" if r["status"] in ("", "0") else r["status"]
            etype = "" if r["etype"] == status else r["etype"]
            why = " ".join(x for x in (status, etype) if x)
            groups.append(self._group("trace", r, r["svc"], f"{r['span_name']} {why}", f"{r['span_name']} {why}",
                                      {"status": status, "error_type": etype}, {"route": r["route"]}))
        return groups

    def _error_lines(self, w, only, named) -> list[ErrorGroup]:
        scripts = f"{NS} IN ({', '.join(map(_lit, BACKUP_NAMESPACES))}) AND match({_PLAIN}, {_lit(SCRIPT_FAILED)})"
        rows = self.query(
            f"SELECT {SVC} AS svc, {NS} AS ns, {WHAT} AS what, attributes_string['error.type'] AS etype, "
            "attributes_string['http.route'] AS route, "
            "toString(attributes_number['http.response.status_code']) AS status, "
            "attributes_string['sqlstate'] AS sqlstate, attributes_string['logger'] AS logger, "
            f"{FLUX} AS kind, if(kind = '', '', JSONExtractString(body, 'name')) AS obj, "
            "if(kind = '', '', JSONExtractString(body, 'namespace')) AS obj_ns, "
            "argMax(resources_string['k8s.pod.name'], timestamp) AS pod, "
            "argMax(resources_string['k8s.container.name'], timestamp) AS container, "
            f"argMax(substringUTF8({TXT}, 1, 600), timestamp) AS sample, count() AS n, {_LOG_TIMES}, "
            "groupUniqArrayIf(3)(trace_id, trace_id != '') AS tids "
            f"FROM {LOGS} AND NOT ({EVENT}){only} AND ({LVL} IN {_BAD} OR ({scripts})) "
            # A line of a failed span that's in this answer is that error again. The filters are in here too, so a span
            # the answer leaves out never hides its line.
            f"AND (trace_id = '' OR trace_id NOT IN (SELECT toString(trace_id) FROM {SPANS} AND has_error{only})) "
            "GROUP BY svc, ns, what, etype, route, status, sqlstate, logger, kind, obj, obj_ns "
            "ORDER BY n DESC LIMIT 100",
            **(_window("logs", w) | _window("traces", w)), **named)
        groups = []
        for r in rows:
            status = "" if r["status"] in ("", "0") else r["status"]
            extra = " ".join(x for x in (r["route"], status, "" if r["etype"] == status else r["etype"],
                                         r["sqlstate"] and f"SQLSTATE {r['sqlstate']}",
                                         "" if r["what"] else r["logger"]) if x)
            what = f"{r['what']} {extra}".strip() or "(no text is kept for this container)"
            labels = {"route": r["route"], "kind": r["kind"], "name": r["obj"], "namespace": r["obj_ns"],
                      "pod": r["pod"], "container": r["container"]}
            if r["ns"] in BACKUP_NAMESPACES:
                labels["component"] = _component(r["ns"], r["sample"])
            groups.append(self._group("log", r, r["svc"], what, r["sample"] or what, {
                "status": status, "error_type": r["etype"], "text": r["sample"], "logger": r["logger"],
                "sqlstate": r["sqlstate"], "kind": r["kind"]}, labels))
        return groups

    def _warnings(self, w, named) -> list[ErrorGroup]:
        # An event names an object, not a service: a service's objects have its name, or start with it and a dash.
        only = ""
        if "service" in named:
            only += f" AND ({OBJ} = {{service:String}} OR startsWith({OBJ}, concat({{service:String}}, '-')))"
        if "namespace" in named:
            only += f" AND {NS} = {{namespace:String}}"
        rows = self.query(
            f"SELECT {NS} AS ns, {KIND} AS kind, {OBJ} AS obj, attributes_string['k8s.event.reason'] AS reason, "
            f"argMax(substringUTF8(body, 1, 600), timestamp) AS sample, count() AS n, {_LOG_TIMES} "
            f"FROM {LOGS} AND {EVENT} AND {LVL} IN ('WARN', 'ERROR'){only} "
            "GROUP BY ns, kind, obj, reason ORDER BY n DESC LIMIT 100",
            **_log_window(w.start_ms, w.end_ms), **named)
        groups = []
        for r in rows:
            labels = {"kind": r["kind"], "name": r["obj"], "namespace": r["ns"], "reason": r["reason"],
                      "pod": r["obj"] if r["kind"] == "Pod" else ""}
            if r["ns"] in BACKUP_NAMESPACES:
                labels["component"] = _component(r["ns"], "")
            groups.append(self._group("event", r, "", f"{r['reason']} {r['kind']}/{r['obj']}", r["sample"], {
                "reason": r["reason"], "kind": r["kind"], "name": r["obj"], "text": r["sample"]}, labels))
        return groups

    @staticmethod
    def _group(source, r, service, what, sample, fields, labels) -> ErrorGroup:
        return ErrorGroup(source=source, service=clean(service), namespace=clean(r["ns"]), what=clean(what),
                          error_type=error_type(source, {**fields, "namespace": r["ns"]}), count=int(r["n"]),
                          first_ms=int(r["first_ms"]), last_ms=int(r["last_ms"]), sample=clean(sample),
                          trace_ids=[clean(t) for t in r.get("tids", []) if t][:3],
                          labels={k: clean(v) for k, v in labels.items() if v})

    # ---------- search ----------
    def search(self, signal: str, filters: list[dict], w: Window, group_by=None) -> tuple[list[dict], list[dict]]:
        """Counts by group (`group_by`: a field or up to 3), the biggest first, and the newest few records, short."""
        if signal not in ("logs", "traces"):
            raise Refused("signal is logs or traces. For a metric, use its summary.")
        only, params = _filters(signal, filters)
        if group_by is None or group_by == []:
            group_by = ["service", "severity" if signal == "logs" else "name"]
        fields = [group_by] if isinstance(group_by, str) else group_by
        if not isinstance(fields, list) or len(fields) > 3:
            raise Refused("group_by is a field, or a list of at most 3.")
        exprs, grouped = [], dict(params)
        for i, name in enumerate(fields):
            expr, more = _field(signal, _text(name, "group_by"), f"g{i}")
            grouped.update(more)
            exprs.append(f"{expr} AS g{i}")
        table, span = (LOGS if signal == "logs" else SPANS), _window(signal, w)
        rows = self.query(f"SELECT {', '.join(exprs)}, count() AS n FROM {table}{only} "
                          f"GROUP BY {', '.join(f'g{i}' for i in range(len(fields)))} ORDER BY n DESC LIMIT 50",
                          **span, **grouped)
        groups = [{**{name: clean(r[f"g{i}"]) for i, name in enumerate(fields)}, "count": int(r["n"])} for r in rows]
        if signal == "logs":
            rows = self.query(
                f"SELECT intDiv(timestamp, 1000000) AS at_ms, {SVC} AS svc, {NS} AS ns, {LVL} AS lvl, "
                f"trace_id AS tid, substringUTF8({TXT}, 1, 600) AS txt_cut "
                f"FROM {table}{only} ORDER BY timestamp DESC LIMIT {MAX_SAMPLES}", **span, **params)
            samples = [{"time_ms": int(r["at_ms"]), "service": clean(r["svc"]), "namespace": clean(r["ns"]),
                        "level": clean(r["lvl"]), "text": clean(r["txt_cut"]), "trace_id": clean(r["tid"])}
                       for r in rows]
        else:
            rows = self.query(
                f"SELECT toUnixTimestamp64Milli(timestamp) AS at_ms, {SVC} AS svc, {NS} AS ns, name AS span_name, "
                f"{MS} AS ms, has_error AS failed, {STATUS} AS status, toString(trace_id) AS tid "
                f"FROM {table}{only} ORDER BY timestamp DESC LIMIT {MAX_SAMPLES}", **span, **params)
            samples = [{"time_ms": int(r["at_ms"]), "service": clean(r["svc"]), "namespace": clean(r["ns"]),
                        "name": clean(r["span_name"]), "duration_ms": r["ms"], "error": bool(r["failed"]),
                        "status": "" if r["status"] == "0" else clean(r["status"]), "trace_id": clean(r["tid"])}
                       for r in rows]
        return groups, samples[:MAX_SAMPLES]

    # ---------- one trace ----------
    def trace(self, trace_id: str) -> tuple[list[dict], list[dict]]:
        """Its spans (the failed ones, then the slowest, at most 500) and its log lines by level."""
        tid = trace_id.strip().lower() if isinstance(trace_id, str) else ""
        if not re.fullmatch(r"[0-9a-f]{32}", tid) or not tid.strip("0"):
            raise Refused("A trace ID is 32 hexadecimal digits.")
        seen = self.query("SELECT toUnixTimestamp64Milli(min(start)) AS first_ms, "
                          "toUnixTimestamp64Milli(max(`end`)) AS last_ms "
                          "FROM signoz_traces.distributed_trace_summary WHERE trace_id = {trace_id:String} "
                          "GROUP BY trace_id", trace_id=tid)
        spans, held = [], ""
        times = {}
        if seen:
            # An hour each side: a line can come well after the last span began.
            start, end = int(seen[0]["first_ms"]) - HOUR, int(seen[0]["last_ms"]) + HOUR
            rows = self.query(
                f"SELECT span_id AS sid, parent_span_id AS parent, {SVC} AS svc, name AS span_name, "
                f"kind_string AS kind, toUnixTimestamp64Milli(timestamp) AS at_ms, {MS} AS ms, has_error AS failed, "
                f"{STATUS} AS status, attributes_string['error.type'] AS etype "
                f"FROM {SPANS} AND trace_id = {{trace_id:String}} "
                f"ORDER BY has_error DESC, duration_nano DESC LIMIT {MAX_SPANS}",
                trace_id=tid, **_span_window(start, end))
            spans = [{"span_id": clean(r["sid"]), "parent_id": clean(r["parent"]), "service": clean(r["svc"]),
                      "name": clean(r["span_name"]), "kind": clean(r["kind"]), "start_ms": int(r["at_ms"]),
                      "duration_ms": r["ms"], "error": bool(r["failed"]),
                      "status": "" if r["status"] == "0" else clean(r["status"]), "error_type": clean(r["etype"])}
                     for r in rows]
            held, times = LOGS + " AND ", _log_window(start, end)
        rows = self.query(f"SELECT {LVL} AS lvl, count() AS n "
                          f"FROM {held or 'signoz_logs.distributed_logs_v2 WHERE '}trace_id = {{trace_id:String}} "
                          "GROUP BY lvl ORDER BY n DESC LIMIT 20", trace_id=tid, **times)
        return spans, [{"level": clean(r["lvl"]) or "none", "count": int(r["n"])} for r in rows]

    # ---------- metrics ----------
    def metric(self, name: str, filters: list[dict], w: Window) -> dict:
        """A metric's numbers over the window, all its matching series together.

        `kind` is `gauge` (the values themselves) or `increase` (a counter: how much it rose in each `step_s` seconds);
        with no series it's empty and every number is None.
        """
        name = _text(name, "A metric's name")
        only, params = _filters("metrics", filters)
        step_s = next((s for s in (60, 300, 900, 1800) if (w.end_ms - w.start_ms) / 1000 / s <= 200), 3600)
        result = {"min": None, "avg": None, "p95": None, "max": None, "last": None, "direction": "steady", "unit": "",
                  "kind": "", "series": 0, "step_s": step_s}
        # A series has one row an hour, at the start of it.
        series = ("FROM signoz_metrics.distributed_time_series_v4 WHERE metric_name = {metric:String} "
                  "AND unix_milli >= {from_hour:Int64} AND unix_milli <= {to_ms:Int64}" + only)
        params |= {"metric": name, "from_hour": w.start_ms // HOUR * HOUR - HOUR, "to_ms": w.end_ms}
        about = self.query("SELECT type, temporality, is_monotonic, unit, uniqExact(fingerprint) AS series "
                           f"{series} GROUP BY type, temporality, is_monotonic, unit ORDER BY series DESC LIMIT 1",
                           **params)
        if not about:
            return result
        about = about[0]
        samples = ("FROM signoz_metrics.distributed_samples_v4 WHERE metric_name = {metric:String} "
                   "AND unix_milli >= {from_ms:Int64} AND unix_milli <= {to_ms:Int64} AND isFinite(value) "
                   f"AND fingerprint IN (SELECT DISTINCT fingerprint {series} "
                   "AND type = {type:String} AND temporality = {temporality:String})")
        params |= {"from_ms": w.start_ms, "type": about["type"], "temporality": about["temporality"]}
        step = "intDiv(unix_milli, {step_ms:Int64}) * {step_ms:Int64} AS t"
        stepped = {**params, "step_ms": step_s * 1000}
        rises = bool(about["is_monotonic"]) or about["type"] not in ("Gauge", "Sum")
        result |= {"unit": clean(about["unit"]), "series": int(about["series"]), "kind": "gauge"}
        if about["temporality"] == "Delta":
            points = self.query(f"SELECT {step}, sum(value) AS v {samples} GROUP BY t ORDER BY t LIMIT 500", **stepped)
            result["kind"] = "increase"
        elif about["temporality"] == "Cumulative" and rises:
            # A value under the one before it is a restart: the counter began again at 0.
            points = self.query(
                f"SELECT {step}, sum(multiIf(prev IS NULL, 0, value < prev, value, value - prev)) AS v FROM ("
                "SELECT unix_milli, value, lagInFrame(toNullable(value)) OVER (PARTITION BY fingerprint "
                "ORDER BY unix_milli ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS prev "
                f"{samples}) GROUP BY t ORDER BY t LIMIT 500", **stepped)
            result["kind"] = "increase"
        else:
            points = self.query(f"SELECT t, avg(newest) AS v FROM (SELECT {step}, fingerprint, "
                                f"argMax(value, unix_milli) AS newest {samples} GROUP BY t, fingerprint) "
                                "GROUP BY t ORDER BY t LIMIT 500", **stepped)
            whole = self.query("SELECT count() AS n, min(value) AS low, avg(value) AS mean, "
                               f"quantile(0.95)(value) AS p95, max(value) AS high {samples}", **params)
            if whole and int(whole[0]["n"]):
                result |= {"min": whole[0]["low"], "avg": whole[0]["mean"], "p95": whole[0]["p95"],
                           "max": whole[0]["high"]}
        values = [p["v"] for p in points if p["v"] is not None]
        if not values:
            return result
        if result["kind"] == "increase":
            result |= {"min": min(values), "avg": sum(values) / len(values), "max": max(values),
                       "p95": sorted(values)[math.ceil(0.95 * len(values)) - 1]}
        result |= {"last": values[-1], "direction": _direction(values)}
        return result

    # ---------- names ----------
    def names(self, kind: str, w: Window, contains: str | None = None) -> list[str]:
        """The names seen in the window, to write a filter with."""
        if kind not in ("services", "metrics", "namespaces", "fields"):
            raise Refused("kind is services, metrics, namespaces or fields.")
        named = {}
        if contains is not None:
            named["contains"] = _text(contains, "contains")
        series = ("signoz_metrics.distributed_time_series_v4 WHERE unix_milli >= {from_hour:Int64} "
                  "AND unix_milli <= {to_ms:Int64}")
        series_window = {"from_hour": w.start_ms // HOUR * HOUR - HOUR, "to_ms": w.end_ms}
        maps = "arrayJoin(arrayConcat(mapKeys(resources_string), mapKeys(attributes_string), " \
               "mapKeys(attributes_number), mapKeys(attributes_bool)))"
        logs, spans = _window("logs", w), _window("traces", w)
        asks = {"services": [(SVC, f"{LOGS} AND NOT ({EVENT})", logs), (SVC, SPANS, spans)],
                "namespaces": [(NS, LOGS, logs), (NS, SPANS, spans)],
                "metrics": [("metric_name", series, series_window)],
                "fields": [(maps, LOGS, logs), (maps, SPANS, spans),
                           ("arrayJoin(JSONExtractKeys(labels))", series, series_window)]}[kind]
        found = set()
        for expr, table, window in asks:
            match = " WHERE positionCaseInsensitiveUTF8(found, {contains:String}) > 0" if named else ""
            rows = self.query(f"SELECT found FROM (SELECT DISTINCT {expr} AS found FROM {table}){match} "
                              f"ORDER BY found LIMIT {MAX_NAMES}", **window, **named)
            found |= {clean(r["found"]) for r in rows}
        return sorted(found - {""})[:MAX_NAMES]

    # ---------- the store itself ----------
    def _newest_metric(self, now_ms: int) -> list[dict]:
        """A week of samples is too many to read at once: the last hour, then a day at a time, until one has any."""
        rows = []
        for start, end in [(now_ms - HOUR, now_ms), *((now_ms - (d + 1) * DAY, now_ms - d * DAY) for d in range(7))]:
            rows = self.query("SELECT count() AS n, max(unix_milli) AS last_ms FROM signoz_metrics.distributed_samples_v4 "
                              "WHERE unix_milli >= {from_ms:Int64} AND unix_milli <= {to_ms:Int64}",
                              from_ms=start, to_ms=end)
            if rows and int(rows[0]["n"]):
                break
        return rows

    def status(self, now_ms: int) -> dict:
        """When each signal (7 days back) and service (a day back) was last seen, the space used, and how many lines
        lost their text to the allowlist in the last day."""
        week, day = Window(now_ms - 7 * DAY, now_ms), Window(now_ms - DAY, now_ms)
        seen = {
            "logs": self.query("SELECT count() AS n, intDiv(max(timestamp), 1000000) AS last_ms "
                               f"FROM {LOGS}", **_window("logs", week)),
            "traces": self.query("SELECT count() AS n, toUnixTimestamp64Milli(max(timestamp)) AS last_ms "
                                 f"FROM {SPANS}", **_window("traces", week)),
            "metrics": self._newest_metric(now_ms)}
        services = Counter()
        for row in (self.query(f"SELECT {SVC} AS svc, intDiv(max(timestamp), 1000000) AS last_ms "
                               f"FROM {LOGS} AND NOT ({EVENT}) GROUP BY svc ORDER BY last_ms DESC LIMIT 200",
                               **_window("logs", day))
                    + self.query(f"SELECT {SVC} AS svc, toUnixTimestamp64Milli(max(timestamp)) AS last_ms "
                                 f"FROM {SPANS} GROUP BY svc ORDER BY last_ms DESC LIMIT 200",
                                 **_window("traces", day))):
            name = clean(row["svc"])
            if name:
                services[name] = max(services[name], int(row["last_ms"]))
        lost = self.query("SELECT sum(value) AS lost FROM signoz_metrics.distributed_samples_v4 "
                          "WHERE metric_name = 'kit.telemetry.dropped' "
                          "AND unix_milli >= {from_ms:Int64} AND unix_milli <= {to_ms:Int64}",
                          from_ms=day.start_ms, to_ms=day.end_ms)
        disks = self.query("SELECT name, free_space AS free, total_space AS total FROM system.disks "
                           "ORDER BY name LIMIT 20")
        held = self.query("SELECT database, sum(bytes_on_disk) AS held, sum(rows) AS row_count FROM system.parts "
                          "WHERE active AND startsWith(database, 'signoz_') "
                          "GROUP BY database ORDER BY held DESC LIMIT 20")
        return {"signals": {k: int(r[0]["last_ms"]) if r and int(r[0]["n"]) else None for k, r in seen.items()},
                "services": [{"service": s, "last_ms": ms} for s, ms in services.most_common()],
                "disks": [{"name": clean(d["name"]), "free_bytes": int(d["free"]), "total_bytes": int(d["total"])}
                          for d in disks],
                "databases": [{"name": clean(d["database"]), "bytes": int(d["held"]), "rows": int(d["row_count"])}
                              for d in held],
                "dropped": int(lost[0]["lost"] or 0) if lost else 0}


def _direction(values: list[float]) -> str:
    """The last third against the first: a tenth of the larger one is a change."""
    third = len(values) // 3
    if not third:
        return "steady"
    first, last = sum(values[:third]) / third, sum(values[-third:]) / third
    if abs(last - first) <= 0.1 * max(abs(first), abs(last)):
        return "steady"
    return "rising" if last > first else "falling"
