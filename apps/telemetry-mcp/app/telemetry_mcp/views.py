"""One-off views: SigNoz dashboards made when no template fits. They carry the tag `claude-view`, and nothing here
changes or deletes a dashboard without it."""
import re
import secrets
from datetime import datetime, timezone

import yaml

from .reply import DAY, Refused, clean

TAG, MAX_PANELS = "claude-view", 8
GIT = "made-by"     # the tag on every dashboard that Git keeps

_PLUGINS = {"timeseries": ("signoz/TimeSeriesPanel", "time_series"), "table": ("signoz/TablePanel", "scalar"),
            "list": ("signoz/ListPanel", "raw"), "number": ("signoz/NumberPanel", "scalar")}
_SIGNALS = ("logs", "traces", "metrics")
_FIELDS = {"title", "kind", "signal", "filter", "metric", "aggregation", "group_by"}
_FIELD = re.compile(r"[A-Za-z_][A-Za-z0-9_.]{0,99}")
_METRIC = re.compile(r"[A-Za-z_][A-Za-z0-9_.:/-]{0,199}")
# SigNoz puts an aggregation into its SQL, so only these forms pass.
_AGGREGATION = re.compile(r"(?:count|rate)\(\)|(?:count_distinct|sum|avg|min|max|p50|p75|p90|p95|p99)"
                          r"\([A-Za-z_][A-Za-z0-9_.]{0,99}\)")
# How a metric is put together: over time, across series, and down to one number.
_METRIC_AGGREGATIONS = {"latest": ("latest", "sum", "last"), "sum": ("sum", "sum", "sum"), "avg": ("avg", "avg", "avg"),
                        "min": ("min", "min", "min"), "max": ("max", "max", "max"), "rate": ("rate", "sum", "avg"),
                        "increase": ("increase", "sum", "sum"),
                        **{p: ("rate", p, "avg") for p in ("p50", "p75", "p90", "p95", "p99")}}
_LIST_COLUMNS = {
    "logs": [{"name": "body", "fieldContext": "log", "fieldDataType": "string"}],
    "traces": [{"name": "service.name", "fieldContext": "resource", "fieldDataType": "string"},
               {"name": "name", "fieldContext": "span", "fieldDataType": "string"},
               {"name": "duration_nano", "fieldContext": "span", "fieldDataType": "number"}]}


def _number(value, what: str) -> int:
    if isinstance(value, str) and re.fullmatch(r"#?[0-9]{1,9}", value.strip()):
        value = int(value.strip().lstrip("#"))
    if isinstance(value, bool) or not isinstance(value, int) or not 0 < value < 10**9:
        raise Refused(f"The {what} is its number, such as 12.")
    return value


def _text(value, limit: int) -> str:
    return clean(value, limit).strip() if isinstance(value, str) else ""


def _slug(text: str, limit: int) -> str:
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")[:limit].strip("-")


# ---------- what a view holds ----------
def _query(panel: dict, refuse) -> dict:
    kind, signal = panel["kind"], panel["signal"]
    metric, aggregation, names = panel.get("metric"), panel.get("aggregation"), panel.get("group_by") or []
    query = {"name": "A", "signal": signal}
    if wanted := panel.get("filter"):
        if not isinstance(wanted, str) or len(wanted) > 1000:
            raise refuse("its filter is a SigNoz filter expression of at most 1,000 characters")
        query["filter"] = {"expression": clean(wanted, 1000)}
    if metric and signal != "metrics":
        raise refuse("only a panel with the signal metrics names a metric")
    if kind == "list":
        if signal == "metrics" or aggregation or names:
            raise refuse("a list shows logs or traces, with no aggregation or group_by")
        return query | {"order": [{"key": {"name": "timestamp"}, "direction": "desc"}], "limit": 50}
    if signal == "metrics":
        if not isinstance(metric, str) or not _METRIC.fullmatch(metric):
            raise refuse("it needs a metric's name")
        if not isinstance(aggregation, str) or aggregation not in _METRIC_AGGREGATIONS:
            raise refuse(f"a metric's aggregation is one of {', '.join(_METRIC_AGGREGATIONS)}")
        over_time, across, reduce = _METRIC_AGGREGATIONS[aggregation]
        how = {"metricName": metric, "timeAggregation": over_time, "spaceAggregation": across}
        query["aggregations"] = [how if kind == "timeseries" else how | {"reduceTo": reduce}]
    else:
        aggregation = aggregation or "count()"
        if not isinstance(aggregation, str) or not _AGGREGATION.fullmatch(aggregation):
            raise refuse("its aggregation is count(), rate(), or one of count_distinct sum avg min max p50 p75 p90 p95 "
                         "p99 with a field, such as p95(duration_nano)")
        query["aggregations"] = [{"expression": aggregation}]
    if not isinstance(names, list) or len(names) > 5 or not all(isinstance(n, str) and _FIELD.fullmatch(n) for n in names):
        raise refuse("group_by is a list of at most 5 field names")
    if names:
        # A metric's labels are all read as attributes. For logs and traces SigNoz finds where a field is itself.
        where = {"fieldContext": "attribute", "fieldDataType": "string"} if signal == "metrics" else {}
        query["groupBy"] = [{"name": n} | where for n in names]
        if kind == "timeseries":
            query["legend"] = "/".join(f"{{{{{n}}}}}" for n in names)
    return query


def _panel(n: int, panel) -> dict:
    def refuse(why):
        return Refused(f"Panel {n}: {why}.")
    if not isinstance(panel, dict) or set(panel) - _FIELDS:
        raise refuse(f"it holds only {', '.join(sorted(_FIELDS))}")
    kind, signal, title = panel.get("kind"), panel.get("signal"), _text(panel.get("title"), 128)
    if not isinstance(kind, str) or kind not in _PLUGINS:
        raise refuse(f"its kind is one of {', '.join(_PLUGINS)}")
    if not isinstance(signal, str) or signal not in _SIGNALS:
        raise refuse(f"its signal is one of {', '.join(_SIGNALS)}")
    if not title:
        raise refuse("it needs a title")
    plugin, query_kind = _PLUGINS[kind]
    return {"kind": "Panel", "spec": {
        "display": {"name": title},
        "links": [],
        "plugin": {"kind": plugin, "spec": {"selectFields": _LIST_COLUMNS[signal]}
                   if kind == "list" and signal in _LIST_COLUMNS else {}},
        "queries": [{"kind": query_kind, "spec": {"name": "A", "plugin": {
            "kind": "signoz/BuilderQuery", "spec": _query(panel, refuse)}}}]}}


def _layout(panels: list[dict]) -> list[dict]:
    """Two to a row; a table or a list has a row of its own."""
    items, x, y = [], 0, 0
    for n, panel in enumerate(panels, 1):
        width = 12 if panel["kind"] in ("table", "list") else 6
        if x + width > 12:
            x, y = 0, y + 6
        items.append({"x": x, "y": y, "width": width, "height": 6, "content": {"$ref": f"#/spec/panels/panel-{n}"}})
        x += width
    return items


def _asked(title, missing, panels, error) -> tuple[str, str, dict]:
    """The title, what's missing and the error's own words, or a refusal."""
    title, missing = _text(title, 128), _text(missing, 500)
    if not missing:
        raise Refused("A one-off needs `missing`: what this error needs that no template shows. Try list_templates first.")
    if not title:
        raise Refused("A one-off needs a title.")
    if not isinstance(panels, list) or not 1 <= len(panels) <= MAX_PANELS:
        raise Refused(f"A one-off has 1 to {MAX_PANELS} panels.")
    if error is not None and not isinstance(error, dict):
        raise Refused("The error is an object with any of error_type, service and namespace.")
    return title, missing, {k: t for k in ("error_type", "service", "namespace") if (t := _text((error or {}).get(k), 100))}


def build(title, missing, panels, error, issue, alert) -> dict:
    """The dashboard SigNoz takes. Every panel is a builder query: nothing a caller sends can be SQL or PromQL."""
    title, missing, error = _asked(title, missing, panels, error)
    made = [_panel(n, p) for n, p in enumerate(panels, 1)]
    tags = [{"key": TAG, "value": "true"}]
    if issue is not None:
        tags.append({"key": "issue", "value": str(_number(issue, "issue"))})
    if alert := re.sub(r"[^A-Za-z0-9$_@#{}:.+=/-]+", "-", _text(alert, 100)).strip("-"):
        tags.append({"key": "alert", "value": alert})
    about = f" For: {', '.join(error.values())}." if error else ""
    return {
        "schemaVersion": "v6",
        "name": "-".join(filter(None, (TAG, _slug(title, 40), secrets.token_hex(4)))),
        "tags": tags,
        "spec": {
            "display": {"name": title, "description": f"A one-off. No template shows: {missing}{about}"},
            "variables": [],
            "panels": {f"panel-{n}": p for n, p in enumerate(made, 1)},
            "layouts": [{"kind": "Grid", "spec": {"items": _layout(panels)}}],
            "duration": "1h",
            "refreshInterval": "1m",
            "links": []}}


def draft(title, missing, panels, error) -> str:
    """A manifest to start from, if the view is worth making a template."""
    title, missing, error = _asked(title, missing, panels, error)
    for n, p in enumerate(panels, 1):
        _panel(n, p)
    return yaml.safe_dump({
        "name": _slug(title, 50) or "new-template",
        "title": title,
        "fits": {"services": [error.get("service", "*")], "namespaces": [error.get("namespace", "*")],
                 "error_types": [error.get("error_type", "unknown")],
                 "signals": list(dict.fromkeys(p["signal"] for p in panels))},
        "use_when": f"The error needs this, which no other template shows: {missing}",
        "not_for": "To be written: the errors another template already covers.",
        "variables": {},
        "window": {"before": "30m", "after": "10m"}}, sort_keys=False, allow_unicode=True, width=110)


# ---------- the views SigNoz has ----------
def _tags(row: dict) -> dict:
    return {t["key"]: t.get("value") for t in row.get("tags") or [] if isinstance(t, dict) and "key" in t}


def _ours(tags: dict) -> bool:
    return TAG in tags and GIT not in tags


def _ms(text):
    """An ISO time in milliseconds, or None."""
    try:
        t = datetime.fromisoformat(text)
        return int((t if t.tzinfo else t.replace(tzinfo=timezone.utc)).timestamp() * 1000)
    except (TypeError, ValueError, OverflowError):
        return None


class Views:
    """`now` is a function that gives the time in milliseconds."""

    def __init__(self, signoz, days_after_issue: int, days: int, now):
        self._signoz, self._days_after_issue, self._days, self._now = signoz, days_after_issue, days, now

    def _view(self, id) -> tuple[dict, dict]:
        row = self._signoz.get(id)
        tags = _tags(row)
        if not _ours(tags):
            raise Refused(f"That dashboard isn't a one-off (no {TAG} tag, or it's kept in Git), so it's left alone.")
        return row, tags

    def _tag(self, id, row: dict, key: str, value: str) -> None:
        tags = [{"key": t["key"], "value": t["value"]} for t in row["tags"]] + [{"key": key, "value": value}]
        body = {k: row[k] for k in ("schemaVersion", "name", "spec", "image") if row.get(k)}
        self._signoz.update(id, body | {"tags": tags})

    def create(self, title, missing, panels, error=None, issue=None, alert=None) -> dict:
        body = build(title, missing, panels, error, issue, alert)
        text = draft(title, missing, panels, error)
        tags = _tags(body)
        return {"id": self._signoz.create(body)["id"], "title": body["spec"]["display"]["name"],
                "missing": _text(missing, 500), "issue": int(tags["issue"]) if "issue" in tags else None,
                "alert": tags.get("alert"), "draft": text}

    def list(self) -> list[dict]:
        found = []
        for row in self._signoz.dashboards():
            tags = _tags(row)
            if not _ours(tags):
                continue
            issue, discussion = (int(v) if re.fullmatch(r"[0-9]{1,9}", v := str(tags.get(k))) else tags.get(k)
                                 for k in ("issue", "discussion"))
            display = (row.get("spec") or {}).get("display") or {}
            found.append({"id": row.get("id"), "title": clean(display.get("name") or row.get("name"), 128),
                          "made": row.get("createdAt"), "issue": issue, "alert": tags.get("alert"),
                          "discussion": discussion, "keep": "keep" in tags})
        return found

    def keep(self, id) -> None:
        row, tags = self._view(id)
        if "keep" not in tags:
            self._tag(id, row, "keep", "true")

    def note_discussion(self, id, number) -> None:
        number = str(_number(number, "discussion"))
        row, tags = self._view(id)
        if "discussion" not in tags:
            self._tag(id, row, "discussion", number)
        elif tags["discussion"] != number:
            raise Refused(f"That view already has discussion {tags['discussion']}.")

    def delete(self, id, issue_closed_at=None, discussion_closed=False) -> None:
        """What the caller can't prove is refused; the tags and the view's age come from SigNoz."""
        row, tags = self._view(id)
        if "keep" in tags:
            raise Refused("That view is tagged keep, so it stays.")
        if "discussion" in tags and discussion_closed is not True:
            raise Refused(f"That view's discussion {tags['discussion']} is still open, so it stays.")
        if "issue" in tags:
            since, days, what = _ms(issue_closed_at), self._days_after_issue, f"issue {tags['issue']} closed"
        else:
            since, days, what = _ms(row.get("createdAt")), self._days, "it was made"
        if since is None or self._now() - since < days * DAY:
            raise Refused(f"That view stays until {days} days after {what}.")
        self._signoz.delete(id)
