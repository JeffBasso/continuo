"""MCP over HTTP, behind a bearer token: one JSON-RPC message in a POST, one JSON reply, nothing kept in between.

It reports itself the way every app here does: each line on stdout is one JSON object with the trace_id and span_id of a
span it exports. A line names the tool that was called and how that went, never an argument, a reply or a header.
"""
import hmac
import json
import logging
import sys
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.sdk.trace.sampling import ALWAYS_ON
from opentelemetry.trace import SpanKind, StatusCode
from opentelemetry.trace.propagation.tracecontext import TraceContextTextMapPropagator

from .reply import Refused

PATH = "/telemetry"
VERSIONS = ("2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25")     # every one a client can ask for in initialize
MAX_BODY = 64 * 1024
METHODS = ("initialize", "ping", "tools/list", "tools/call")

# The SDK logs its failed exports and bad settings, some with the setting's value. Those lines have no span, and a value
# can be a token, so none of them is written.
logging.getLogger("opentelemetry").propagate = False
logging.getLogger("opentelemetry").addHandler(logging.NullHandler())


class Telemetry:
    def __init__(self, service, span_exporter=None, out=sys.stdout):
        self.service, self._out, self._lock = service, out, threading.Lock()
        self.tracer_provider = TracerProvider(sampler=ALWAYS_ON, resource=Resource.create({"service.name": service}),
                                              shutdown_on_exit=False)
        if span_exporter:
            self.tracer_provider.add_span_processor(BatchSpanProcessor(span_exporter))
        self.tracer = self.tracer_provider.get_tracer("telemetry-mcp")

    def log(self, span, level, event, **fields):
        context = span.get_span_context()
        line = {"time": datetime.now(timezone.utc).isoformat(timespec="milliseconds"), "level": level, "event": event,
                "service.name": self.service, "trace_id": f"{context.trace_id:032x}",
                "span_id": f"{context.span_id:016x}", **fields}
        with self._lock:
            self._out.write(json.dumps(line) + "\n")
            self._out.flush()

    def lifecycle(self, event, level="INFO", **fields):
        span = self.tracer.start_span(f"kit.lifecycle {event}", attributes=fields)
        if level == "ERROR":
            span.set_status(StatusCode.ERROR)
        span.end()
        self.log(span, level, event, **fields)

    def close(self, timeout_s):
        """Sends what's left, for at most timeout_s: a collector that's down must not hold up the shutdown."""
        t = threading.Thread(target=self.tracer_provider.shutdown, daemon=True)
        t.start()
        t.join(timeout_s)


class RpcError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code, self.message = code, message


class Handler(BaseHTTPRequestHandler):
    tools = telemetry = token = names = None        # set by serve()
    timeout = 15
    protocol_version = "HTTP/1.1"
    server_version, sys_version = "telemetry-mcp", ""

    def log_message(self, *_args):
        pass                                        # the server's own text lines have no trace

    def version_string(self):
        return self.server_version

    def do_GET(self):
        if self.path == "/healthz":
            self.respond(200, {"ok": True})
        else:
            self.refuse(405 if self.path == PATH else 404)

    def do_DELETE(self):
        self.refuse(405 if self.path == PATH else 404)

    def do_POST(self):
        start, seen = time.perf_counter(), {}
        parent = TraceContextTextMapPropagator().extract({"traceparent": self.headers.get("traceparent", "")})
        span = self.telemetry.tracer.start_span(f"POST {PATH}", context=parent, kind=SpanKind.SERVER)
        try:
            status, body = self.answer(seen)
        except Exception as e:
            status, body = 500, None
            seen.update({"outcome": "error", "error.type": type(e).__name__})
        try:
            self.respond(status, body)
        except OSError as e:                        # the client left before its answer
            seen["error.type"] = seen.get("error.type") or type(e).__name__
        seen["http.response.status_code"] = status
        span.set_attributes(seen)
        if seen["outcome"] == "error":
            span.set_status(StatusCode.ERROR)
        span.end()
        level = {"ok": "INFO", "error": "ERROR"}.get(seen["outcome"], "WARN")
        self.telemetry.log(span, level, "call", **seen, duration_ms=round((time.perf_counter() - start) * 1000, 1))

    def answer(self, seen):
        """The status and the reply; `seen` gets what may be logged."""
        seen["outcome"] = "refused"
        if not self.allowed():                      # first: a stranger learns nothing, not even which paths exist
            seen["outcome"] = "unauthorized"
            self.close_connection = True
            return 401, None
        if self.path != PATH:
            self.close_connection = True
            return 404, None
        length = self.headers.get("Content-Length", "")
        if not (length.isascii() and length.isdigit()):
            self.close_connection = True
            return 411, None
        if len(length) > 9 or int(length) > MAX_BODY:
            self.close_connection = True
            return 413, None
        id = None
        try:
            try:
                message = json.loads(self.rfile.read(int(length)))
            except (ValueError, RecursionError):
                raise RpcError(-32700, "That isn't JSON.") from None
            if not isinstance(message, dict) or not isinstance(message.get("method"), str):
                raise RpcError(-32600, "That isn't one JSON-RPC request.")
            if "id" not in message:                 # a notification: nothing to do, nothing to say
                seen["outcome"] = "ok"
                return 202, None
            id = message["id"]
            result = self.run(message["method"], message.get("params") or {}, seen)
            return 200, {"jsonrpc": "2.0", "id": id, "result": result}
        except RpcError as e:
            seen["outcome"] = "error"
            return 400 if e.code in (-32700, -32600) else 200, {
                "jsonrpc": "2.0", "id": id, "error": {"code": e.code, "message": e.message}}

    def allowed(self):
        try:
            token = self.token().encode()
        except OSError:
            return False
        given = self.headers.get("Authorization", "").encode("latin-1", "replace")
        return bool(token) and hmac.compare_digest(given, b"Bearer " + token)

    def run(self, method, params, seen):
        if method not in METHODS:
            raise RpcError(-32601, "There's no such method.")
        if not isinstance(params, dict):
            raise RpcError(-32602, "params is an object.")
        if method == "initialize":
            asked = params.get("protocolVersion")
            seen["outcome"] = "ok"
            return {"protocolVersion": asked if asked in VERSIONS else VERSIONS[-1], "capabilities": {"tools": {}},
                    "serverInfo": {"name": "telemetry", "version": "1"}, "instructions": self.tools.instructions}
        if method != "tools/call":
            seen["outcome"] = "ok"
            return {"tools": self.tools.listed()} if method == "tools/list" else {}
        name, arguments = params.get("name"), params.get("arguments") or {}
        if not isinstance(name, str) or not isinstance(arguments, dict):
            raise RpcError(-32602, "A call has a tool's name, and its arguments as an object.")
        seen["tool"] = name if name in self.names else "_OTHER"
        try:
            text, data = self.tools.call(name, arguments)
        except Refused as e:
            return {"content": [{"type": "text", "text": str(e)}], "isError": True}
        except Exception as e:
            seen.update({"outcome": "error", "error.type": type(e).__name__})
            return {"content": [{"type": "text", "text": f"The tool failed ({type(e).__name__})."}], "isError": True}
        seen["outcome"] = "ok"
        return {"content": [{"type": "text", "text": text}], "isError": False,
                **({"structuredContent": data} if data is not None else {})}

    def refuse(self, status):
        self.close_connection = True
        self.respond(status, None)

    def respond(self, status, body):
        raw = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        if status == 401:
            self.send_header("WWW-Authenticate", "Bearer")
        if raw:
            self.send_header("Content-Type", "application/json")
        if self.close_connection:
            self.send_header("Connection", "close")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


class Server(ThreadingHTTPServer):
    daemon_threads = True           # so a client that never finishes its request can't keep the process alive
    request_queue_size = 64

    def handle_error(self, request, client_address):
        error = sys.exc_info()[0]
        if not issubclass(error, (ConnectionError, TimeoutError)):      # a client that left
            self.RequestHandlerClass.telemetry.lifecycle("crash", level="ERROR", **{"error.type": error.__name__})


def serve(tools, token, port, telemetry, names) -> Server:
    """The server, not yet serving. `token` is called for each request; `names` are the tools a log line may name."""
    return Server(("0.0.0.0", port), type("Handler", (Handler,), {
        "tools": tools, "token": staticmethod(token), "telemetry": telemetry, "names": frozenset(names)}))
