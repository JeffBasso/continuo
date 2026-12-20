"""Starts the telemetry MCP from its environment (the README lists the settings) and stops it when told to."""
import os
import signal
import sys
import threading
import time
from pathlib import Path

from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter

from .server import Telemetry, serve
from .signoz import Signoz
from .store import Store
from .templates import load
from .tools import NAMES, Tools
from .views import Views

EXPORT_TIMEOUT_S, CLOSE_TIMEOUT_S = 3, 5


def now_ms() -> int:
    return time.time_ns() // 1_000_000


def build(env, telemetry, port=None):
    """The server from its settings. Secrets are files, read on each use, so a new one needs no restart."""
    secrets = Path(env["SECRETS_DIR"])

    def secret(name):
        return lambda: (secrets / name).read_text(encoding="utf-8").strip()

    signoz = Signoz(env["SIGNOZ_URL"], secret("signoz-key"))
    views = Views(signoz, int(env.get("VIEW_DAYS_AFTER_ISSUE", "7")), int(env.get("VIEW_DAYS", "14")), now_ms)
    store = Store(env["CLICKHOUSE_URL"], "telemetry_reader", secret("clickhouse-password"))
    tools = Tools(store, load(Path(env["TEMPLATES_DIR"])), signoz, views, env["PUBLIC_URL"], now_ms)
    return serve(tools, secret("token"), int(env.get("PORT", "8080")) if port is None else port, telemetry, NAMES)


def main() -> int:
    exporter = OTLPSpanExporter(timeout=EXPORT_TIMEOUT_S) if os.environ.get("OTEL_EXPORTER_OTLP_ENDPOINT") else None
    telemetry = Telemetry(os.environ.get("OTEL_SERVICE_NAME", "telemetry-mcp"), span_exporter=exporter)

    def crashed(error_type, *_rest):        # the type only: a message can hold a setting's value
        telemetry.lifecycle("crash", level="ERROR", **{"error.type": error_type.__name__})
        telemetry.close(CLOSE_TIMEOUT_S)

    sys.excepthook = crashed
    server = build(os.environ, telemetry)
    stop = threading.Event()
    for name in (signal.SIGTERM, signal.SIGINT):
        signal.signal(name, lambda *_: stop.set())
    threading.Thread(target=server.serve_forever, daemon=True).start()
    telemetry.lifecycle("startup")
    stop.wait()
    server.shutdown()
    server.server_close()
    telemetry.lifecycle("shutdown")
    telemetry.close(CLOSE_TIMEOUT_S)
    return 0


if __name__ == "__main__":
    sys.exit(main())
