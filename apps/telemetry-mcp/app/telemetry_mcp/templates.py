"""Dashboard templates: what each one's manifest says, which fits an error, and the filled-in link."""
import json
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote, urlencode

import yaml

from .reply import Refused, Window, window

SIGN_IN = ("Sign in to SigNoz first: its sign-in page drops the link's variables and time. "
           "If it asks you to sign in, do, then open the link again.")
GENERAL = "trace-view"          # fits any service, so it always ranks last
ANY, ALL_VALUES = "*", "__ALL__"


@dataclass(frozen=True)
class Manifest:
    name: str
    title: str
    services: list[str]
    namespaces: list[str]
    error_types: list[str]
    signals: list[str]
    use_when: str
    not_for: str
    variables: dict[str, dict]  # name to {"required": bool} and, when it has one, "default"
    before_ms: int
    after_ms: int


# ---------- reading ----------
def _keys(value, at: str, required: tuple, optional: tuple = ()) -> dict:
    if not isinstance(value, dict):
        raise ValueError(f"`{at}` must be a mapping" if at else "a manifest must be a mapping")
    prefix = f"{at}." if at else ""
    for key in required:
        if key not in value:
            raise ValueError(f"missing key `{prefix}{key}`")
    for key in value:
        if key not in required + optional:
            raise ValueError(f"unknown key `{prefix}{key}`")
    return value


def _text(value, at: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"`{at}` must be text")
    return value


def _names(value, at: str) -> list[str]:
    if not isinstance(value, list) or not all(isinstance(v, str) and v for v in value):
        raise ValueError(f"`{at}` must be a list of names")
    return value


def _length(value, at: str) -> int:
    text = _text(value, at)
    try:
        w = window(text, 0)
    except Refused:
        w = None
    if w is None or "/" in text:
        raise ValueError(f"`{at}` must be a length such as 30m or 6h, at most 7 days")
    return w.end_ms - w.start_ms


def _variable(value, at: str) -> dict:
    _keys(value, at, ("required",), ("default",))
    if not isinstance(value["required"], bool):
        raise ValueError(f"`{at}.required` must be true or false")
    if "default" in value:
        _text(value["default"], f"{at}.default")
    return value


def parse(text: str) -> Manifest:
    try:
        raw = yaml.safe_load(text)
    except yaml.YAMLError as e:
        raise ValueError(f"not YAML: {e}") from None
    _keys(raw, "", ("name", "title", "fits", "use_when", "not_for", "variables", "window"))
    fits = _keys(raw["fits"], "fits", ("services", "namespaces", "error_types", "signals"))
    span = _keys(raw["window"], "window", ("before", "after"))
    if not isinstance(raw["variables"], dict):
        raise ValueError("`variables` must be a mapping")
    return Manifest(
        **{key: _text(raw[key], key) for key in ("name", "title", "use_when", "not_for")},
        **{key: _names(value, f"fits.{key}") for key, value in fits.items()},
        variables={_text(name, "variables"): _variable(value, f"variables.{name}")
                   for name, value in raw["variables"].items()},
        before_ms=_length(span["before"], "window.before"), after_ms=_length(span["after"], "window.after"))


def load(folder: Path) -> list[Manifest]:
    """Every `*.yaml` right in the folder, by file name."""
    found = []
    for file in sorted(Path(folder).glob("*.yaml")):
        try:
            found.append(parse(file.read_text(encoding="utf-8")))
        except ValueError as e:
            raise ValueError(f"{file.name}: {e}") from None
    return found


def _every(rule: dict) -> bool:
    """Whether a variable can stand for every value. SigNoz has that for a multi-select list only."""
    return rule.get("default") == ANY


def problems(manifest: Manifest, dashboard: dict) -> list[str]:
    """What differs between a manifest and its dashboard: the name, the variables' names both ways, and which of them
    can be every value."""
    found = []
    if dashboard.get("name") != manifest.name:
        found.append(f"the manifest is named {manifest.name}, its dashboard {dashboard.get('name')}")
    shown = {v["spec"]["name"]: v["spec"] for v in dashboard["spec"].get("variables") or []}
    found += [f"variable {name} is in the manifest, not in the dashboard"
              for name in sorted(manifest.variables.keys() - shown.keys())]
    found += [f"variable {name} is in the dashboard, not in the manifest"
              for name in sorted(shown.keys() - manifest.variables.keys())]
    found += [f"variable {name} defaults to {ANY} in the manifest, so it must be a multi-select with all in the dashboard, "
              "and only then" for name in sorted(shown.keys() & manifest.variables.keys())
              if {bool(shown[name].get("allowAllValue")), bool(shown[name].get("allowMultiple"))}
              != {_every(manifest.variables[name])}]
    return found


# ---------- picking ----------
def _fit(m: Manifest, error: dict):
    """How well a template fits, as a sortable score and why, or None. Only the manifest's own words are quoted."""
    kind, signal = error.get("error_type"), error.get("signal")
    why = []

    by_type = 0
    if kind:
        by_type = 2 if kind in m.error_types else 1 if ANY in m.error_types else 0
        if not by_type:
            return None
        why.append(f"it's for {kind} errors" if by_type == 2 else "it's for any error type")

    # 2: it names this place. 1: it's for any place. 0: it names other places, which only the type can outweigh.
    named = [f"{word} {error[word]}" for word, names in (("namespace", m.namespaces), ("service", m.services))
             if error.get(word) and error[word] in names and error[word] != ANY]
    by_place = 2 if named else 0 if set(m.namespaces + m.services) - {ANY} else 1
    if named:
        why.append("it names " + " and ".join(named))
    elif by_place:
        why.append("it's for any service")

    by_signal = int(bool(signal) and signal in m.signals)
    if by_signal:
        why.append(f"it shows {signal}")

    if not kind:
        asked = error.get("namespace") or error.get("service") or signal
        if not asked or not by_place or (signal and not by_signal and by_place < 2):
            return None
    return (by_type, by_place, by_signal), "; ".join(why)


def rank(manifests, error: dict) -> list[tuple[Manifest, str]]:
    """The templates that fit, best first, each with why: the type counts first, then the place, then the signal."""
    fitting, general = [], []
    for m in manifests:
        if m.name == GENERAL:
            if error.get("trace_id"):
                general.append((m, "there's a trace ID, and this shows that trace"))
            elif error.get("service"):
                general.append((m, "the general view of a service around a time, when nothing more specific fits"))
        elif fit := _fit(m, error):
            fitting.append((*fit, m))
    fitting.sort(key=lambda f: f[0], reverse=True)
    return [(m, why) for _, why, m in fitting] + general


# ---------- links ----------
def link(base_url: str, dashboard_id: str, manifest: Manifest, values: dict[str, str], w: Window) -> str:
    takes = ", ".join(manifest.variables)
    if values.keys() - manifest.variables.keys():
        raise Refused(f"{manifest.name} takes only these variables: {takes}.")
    filled = {}
    for name, rule in manifest.variables.items():
        value = values.get(name, "")
        if not isinstance(value, str):
            raise Refused(f"The variable {name} must be text.")
        value = value or rule.get("default", "")
        if value and _every(rule):      # SigNoz puts a multi-select that a link gives as plain text back to all
            filled[name] = ALL_VALUES if value == ANY else [value]
        elif value == ANY:
            raise Refused(f"The variable {name} takes one value, not every one.")
        elif value:
            filled[name] = value
        elif rule["required"]:
            raise Refused(f"{manifest.name} needs the variable {name}.")
    query = urlencode({"variables": json.dumps(filled, ensure_ascii=False, separators=(",", ":")),
                       "startTime": w.start_ms, "endTime": w.end_ms}, quote_via=quote, safe="", errors="replace")
    return f"{base_url.rstrip('/')}/dashboard/{quote(dashboard_id, safe='')}?{query}"


def around(manifest: Manifest, at_ms: int, now_ms: int) -> Window:
    """The manifest's window around an error, ending now at the latest."""
    at_ms = min(at_ms, now_ms)
    return Window(at_ms - manifest.before_ms, min(at_ms + manifest.after_ms, now_ms))
