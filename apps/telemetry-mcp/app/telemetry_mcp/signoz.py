"""SigNoz's dashboards, through its API with the Editor key. An error never holds the key or what SigNoz sent back."""
import http.client
import json
import re
import urllib.error
import urllib.request

from .reply import Refused

PAGE, MAX_ANSWER = 200, 16 * 1024 * 1024
_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}")


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):     # following one would send the key on with it
        return None


class Signoz:
    """`key` is the key, or a function that reads it, so a new one needs no restart."""

    def __init__(self, url: str, key, timeout_s: float = 10):
        self._base = url.rstrip("/") + "/api/v2/dashboards"
        self._key, self._timeout = key if callable(key) else lambda: key, timeout_s
        self._open = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect).open

    def _call(self, method: str, path: str = "", body=None):
        """The answer's `data`, or None when SigNoz sends nothing back."""
        try:
            headers = {"SIGNOZ-API-KEY": self._key(), "Content-Type": "application/json"}
        except OSError:
            raise Refused("SigNoz's key isn't there yet, so its dashboards can't be reached.") from None
        try:
            req = urllib.request.Request(self._base + path, None if body is None else json.dumps(body).encode(),
                                         headers, method=method)
            with self._open(req, timeout=self._timeout) as r:
                raw = r.read(MAX_ANSWER + 1)
        except urllib.error.HTTPError as e:
            e.close()
            if e.code == 404:
                raise Refused("SigNoz has no dashboard with that id.") from None
            raise Refused(f"SigNoz refused the request (HTTP {e.code}).") from None
        except (OSError, http.client.HTTPException):
            raise Refused("SigNoz didn't answer. It may be down or restarting; try again in a minute.") from None
        except ValueError:     # its text would show a key that can't go in a header
            raise Refused("The request to SigNoz couldn't be made. Its key may be damaged.") from None
        if not raw:
            return None
        try:
            if len(raw) <= MAX_ANSWER:
                return json.loads(raw)["data"]
        except (ValueError, KeyError, TypeError, RecursionError):
            pass
        raise _odd()

    def _one(self, method: str, id, body=None):
        if not isinstance(id, str) or not _ID.fullmatch(id):
            raise Refused("That isn't a dashboard's id. list_views gives the ids.")
        return self._call(method, f"/{id}", body)

    def dashboards(self) -> list[dict]:
        rows = []
        while True:
            page = self._call("GET", f"?limit={PAGE}&offset={len(rows)}")
            try:
                found, total = page["dashboards"] or [], int(page["total"])
            except (KeyError, TypeError, ValueError):
                raise _odd() from None
            if not isinstance(found, list) or not all(isinstance(r, dict) for r in found):
                raise _odd()
            rows += found
            if not found or len(rows) >= total:
                return rows

    def id_of(self, name: str) -> str:
        for row in self.dashboards():
            if row.get("name") == name and row.get("id"):
                return row["id"]
        raise Refused(f"SigNoz has no dashboard named {name}.")

    def get(self, id: str) -> dict:
        data = self._one("GET", id)
        if not isinstance(data, dict):
            raise _odd()
        return data

    def create(self, body: dict) -> dict:
        data = self._call("POST", "", body)
        if not isinstance(data, dict) or not data.get("id"):
            raise _odd()
        return data

    def update(self, id: str, body: dict) -> None:
        self._one("PUT", id, body)

    def delete(self, id: str) -> None:
        self._one("DELETE", id)


def _odd() -> Refused:
    return Refused("SigNoz sent an answer that can't be read.")
