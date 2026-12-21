"""The load of the telemetry stack's capacity test. For a test cluster only: what it writes looks real.

    load.py fill [--days 7] [--base <ms>]    prints SQL that fills the store with a week of backdated telemetry
    load.py search --url http://127.0.0.1:18123 [--now <ms>]
                                             runs ten searches over 1 hour and over 7 days, and times them

fill copies the store's own last ten minutes back over the week, so the copies come at the cluster's real rate and in
its real mix. Pipe it to clickhouse-client as a user that can write. It goes one day at a time on one thread.

search uses the telemetry MCP's own queries (apps/telemetry-mcp), as its account: the password is in the environment
variable TELEMETRY_READER_PASSWORD. A search fails when it's refused, finds nothing, or takes longer than the account's ten seconds.
Standard library only. The order of the whole test is in the component's README.
"""
import argparse
import os
import sys
import time
from dataclasses import dataclass
from pathlib import Path

sys.dont_write_bytecode = True      # no __pycache__ in the tree: the publish check refuses extra files
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "apps/telemetry-mcp/app"))
from telemetry_mcp.reply import DAY, Refused, Window  # noqa: E402
from telemetry_mcp.store import HOUR, Store  # noqa: E402

STEP_MS = 600_000
LIMIT_S = 10
NARROW, WIDE = (512, 65536), (32, 4608)     # rows read and rows written at a time: a log or a span is a wide row
TRACE_ID = "lower(hex(MD5(concat(toString(trace_id), toString(s)))))"


def base_ms(now_ms: int) -> int:
    """The start of the last ten whole minutes that ended at least a minute ago, so they're all stored."""
    return (now_ms - 60_000) // STEP_MS * STEP_MS - STEP_MS


def _copy(table: str, changed: dict[str, str], steps: range, where: str, rows: tuple[int, int]) -> str:
    columns = ", ".join(f"{sql} AS {name}" for name, sql in changed.items())
    # The filter is inside, on the columns as stored: outside it would see the moved ones.
    return (f"INSERT INTO {table} SELECT * EXCEPT s REPLACE ({columns}) FROM (SELECT * FROM {table} WHERE {where}) "
            f"ARRAY JOIN range({steps.start}, {steps.stop}) AS s SETTINGS max_threads = 1, max_insert_threads = 1, "
            f"insert_deduplicate = 0, max_block_size = {rows[0]}, min_insert_block_size_rows = {rows[1]}, "
            "min_insert_block_size_bytes = 16777216;")


def fill(base: int, days: int) -> list[str]:
    """The statements that copy [base, base + ten minutes) over the `days` before it."""
    end, hour, half = base + STEP_MS, base // HOUR * HOUR, base // 1_800_000 * 1800
    out = []
    for d in range(days):
        tens, hours, halves = (range(d * n + 1, (d + 1) * n + 1) for n in (144, 24, 48))
        twos = [range(n, n + 12) for n in tens[::12]]
        out += [
            _copy("signoz_metrics.time_series_v4", {"unix_milli": f"unix_milli - s * {HOUR}"}, hours,
                  f"unix_milli = {hour}", NARROW),
            _copy("signoz_metrics.samples_v4", {"unix_milli": f"unix_milli - s * {STEP_MS}"}, tens,
                  f"unix_milli >= {base} AND unix_milli < {end}", NARROW),
            _copy("signoz_logs.logs_v2_resource", {"seen_at_ts_bucket_start": "seen_at_ts_bucket_start - s * 1800"},
                  halves, f"seen_at_ts_bucket_start = {half}", WIDE),
            *(_copy("signoz_logs.logs_v2", {
                "ts_bucket_start": "intDiv(intDiv(timestamp, 1000000000) - s * 600, 1800) * 1800",
                "timestamp": "timestamp - s * 600000000000",
                "observed_timestamp": "observed_timestamp - s * 600000000000",
                "trace_id": f"if(trace_id = '', '', {TRACE_ID})"}, two,
                    f"timestamp >= {base * 10**6} AND timestamp < {end * 10**6}", WIDE) for two in twos),
            _copy("signoz_traces.traces_v3_resource", {"seen_at_ts_bucket_start": "seen_at_ts_bucket_start - s * 1800"},
                  halves, f"seen_at_ts_bucket_start = {half}", WIDE),
            *(_copy("signoz_traces.signoz_index_v3", {
                "ts_bucket_start": "intDiv(toUnixTimestamp(timestamp) - s * 600, 1800) * 1800",
                "timestamp": "timestamp - toIntervalSecond(s * 600)", "trace_id": TRACE_ID}, two,
                    f"timestamp >= fromUnixTimestamp64Milli({base}) AND timestamp < fromUnixTimestamp64Milli({end})",
                    WIDE) for two in twos),
        ]
    return out


@dataclass
class Result:
    name: str
    window: str
    seconds: float
    ok: bool
    note: str = ""


def _eq(field: str, value: str) -> dict:
    return {"field": field, "op": "=", "value": value}


# What Claude asks most: what fails, why, how slow, one trace, how a number moved, and what there is to ask about.
SEARCHES = {
    "errors, everywhere": lambda s, w, tid: s.errors(w),
    "errors in flux-system": lambda s, w, tid: s.errors(w, None, "flux-system"),
    "log text": lambda s, w, tid: s.search("logs", [{"field": "body", "op": "contains", "value": "failed"}], w),
    "error lines by namespace": lambda s, w, tid: s.search("logs", [_eq("level", "ERROR")], w,
                                                           group_by=["namespace", "container"]),
    "hello's spans by route": lambda s, w, tid: s.search("traces", [_eq("service", "hello")], w,
                                                         group_by=["name", "status"]),
    "slow spans": lambda s, w, tid: s.search("traces", [{"field": "duration_ms", "op": ">", "value": 500}], w),
    "one trace": lambda s, w, tid: s.trace(tid),
    "a gauge": lambda s, w, tid: s.metric("container.memory.usage", [], w),
    "a counter": lambda s, w, tid: s.metric("gotk_reconcile_duration_seconds.bucket", [], w),
    "every field's name": lambda s, w, tid: s.names("fields", w),
}


MAY_BE_EMPTY = {"errors in flux-system"}     # a healthy cluster has none


def _empty(found) -> bool:
    """A search that found nothing read nothing, so it can't pass."""
    if isinstance(found, dict):
        return not found["series"]
    return not (any(found) if isinstance(found, tuple) else found)


def search(store, now_ms: int, trace_of, clock=time.monotonic) -> list[Result]:
    """Each search over 1 hour, then over 7 days. trace_of(window) gives a trace ID from the window's start."""
    out = []
    for label, length in (("1h", HOUR), ("7d", 7 * DAY)):
        w = Window(now_ms - length, now_ms)
        tid = trace_of(w)
        for name, call in SEARCHES.items():
            if name == "one trace" and not tid:
                out.append(Result(name, label, 0, False, "no trace in the window"))
                continue
            begin, note = clock(), ""
            try:
                empty = _empty(call(store, w, tid)) and name not in MAY_BE_EMPTY
            except Refused as e:
                note, empty = str(e), False
            took = clock() - begin
            if not note and took > LIMIT_S:
                note = f"over {LIMIT_S} s"
            if not note and empty:
                note = "found nothing"
            out.append(Result(name, label, took, not note, note))
    return out


def _first_trace(store: Store, w: Window) -> str | None:
    rows = store.query("SELECT toString(trace_id) AS tid FROM signoz_traces.distributed_signoz_index_v3 "
                       "WHERE ts_bucket_start >= {from_s:UInt64} AND ts_bucket_start <= {to_s:UInt64} LIMIT 1",
                       from_s=w.start_ms // 1000, to_s=w.start_ms // 1000 + (w.end_ms - w.start_ms) // 2000)
    return rows[0]["tid"] if rows else None


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="what", required=True)
    f = sub.add_parser("fill")
    f.add_argument("--days", type=int, default=7)
    f.add_argument("--base", type=int)
    q = sub.add_parser("search")
    q.add_argument("--url", required=True)
    q.add_argument("--now", type=int)
    a = p.parse_args(argv)
    now = int(time.time() * 1000)
    if a.what == "fill":
        print("\n".join(fill(a.base or base_ms(now), a.days)))
        return 0
    password = os.environ.get("TELEMETRY_READER_PASSWORD")
    if not password:
        print("TELEMETRY_READER_PASSWORD isn't set", file=sys.stderr)
        return 2
    store = Store(a.url, "telemetry_reader", password)
    try:
        results = search(store, a.now or now, lambda w: _first_trace(store, w))
    except Refused as e:
        print(f"FAIL: {e}", file=sys.stderr)
        return 1
    for r in results:
        print(f"{'ok  ' if r.ok else 'FAIL'} {r.window}  {r.seconds:6.2f} s  {r.name}{': ' + r.note if r.note else ''}")
    failed = sum(not r.ok for r in results)
    print(f"{'PASS' if not failed else 'FAIL'}: {len(results) - failed} of {len(results)} searches within {LIMIT_S} s")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
