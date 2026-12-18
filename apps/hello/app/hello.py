"""hello: answers every request with HELLO_TEXT, and shows how an app on this cluster reports itself.

- Every line it logs is one JSON object on stdout, with the trace_id and span_id of a span it exports. Work outside a
  request (startup, shutdown, a crash) gets its own short root span, "kit.lifecycle {event}".
- Traces and metrics go out over OTLP when OTEL_EXPORTER_OTLP_ENDPOINT is set. Logs don't: the node's agent reads them
  from stdout. If the collector is down, telemetry is dropped and the replies don't change.
- It never logs or exports an exception's message, a path or a header: only its type, the route and the status.

/slow waits a second and /fail answers 500, to test the telemetry with. Requests from the kubelet's probes leave no
trace, metric or line.
"""
import json
import logging
import os
import signal
import sys
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from opentelemetry.exporter.otlp.proto.http.metric_exporter import OTLPMetricExporter
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.metrics.export import PeriodicExportingMetricReader
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.sdk.trace.sampling import ALWAYS_ON
from opentelemetry.trace import SpanKind, StatusCode
from opentelemetry.trace.propagation.tracecontext import TraceContextTextMapPropagator

ROUTES = ("/", "/slow", "/fail")
METHODS = ("GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS")
BUCKETS = (0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10)
EXPORT_TIMEOUT_S = 3
CLOSE_TIMEOUT_S = 5
DRAIN_TIMEOUT_S = 8

# The SDK logs its failed exports and bad settings, some with the setting's value. Those lines have no span, and a value
# can be a token, so none of them is written. This comes before anything of the SDK's is made.
logging.getLogger("opentelemetry").propagate = False
logging.getLogger("opentelemetry").addHandler(logging.NullHandler())


class App:
    def __init__(self, text, service, tracer_provider, meter_provider, out):
        self.reply = (text + "\n").encode()
        self.service = service
        self.tracer_provider = tracer_provider
        self.meter_provider = meter_provider
        self.tracer = tracer_provider.get_tracer("hello")
        self.duration = meter_provider.get_meter("hello").create_histogram(
            "http.server.request.duration", unit="s", description="Duration of HTTP server requests.",
            explicit_bucket_boundaries_advisory=BUCKETS)
        self.sleep = time.sleep
        self._out = out
        self._lock = threading.Lock()

    def log(self, span, level, event, **fields):
        context = span.get_span_context()
        line = {"time": datetime.now(timezone.utc).isoformat(timespec="milliseconds"), "level": level, "event": event,
                "service.name": self.service, "trace_id": f"{context.trace_id:032x}",
                "span_id": f"{context.span_id:016x}", **fields}
        with self._lock:
            self._out.write(json.dumps(line) + "\n")
            self._out.flush()

    def lifecycle(self, event, level="INFO", **fields):
        """Logs a line for work outside a request, in a root span of its own."""
        span = self.tracer.start_span(f"kit.lifecycle {event}", attributes=fields)
        if level == "ERROR":
            span.set_status(StatusCode.ERROR)
        span.end()
        self.log(span, level, event, **fields)

    def serve(self, port):
        app = self

        class Server(ThreadingHTTPServer):
            daemon_threads = True       # so a client that never finishes its request can't keep the process alive
            request_queue_size = 128
            answering = set()

            def process_request(self, request, client_address):
                thread = threading.Thread(target=self.process_request_thread, args=(request, client_address),
                                          daemon=True)
                self.answering.add(thread)
                thread.start()

            def process_request_thread(self, request, client_address):
                try:
                    super().process_request_thread(request, client_address)
                finally:
                    self.answering.discard(threading.current_thread())

            def drain(self, timeout_s):
                """Waits for the requests still being answered, for at most timeout_s."""
                end = time.monotonic() + timeout_s
                for thread in list(self.answering):
                    thread.join(max(0, end - time.monotonic()))

            def handle_error(self, request, client_address):
                error = sys.exc_info()[0]
                if not issubclass(error, ConnectionError):      # a client that left before it asked for anything
                    app.lifecycle("crash", level="ERROR", **{"error.type": error.__name__})

        return Server(("0.0.0.0", port), type("Handler", (Handler,), {"app": app}))

    def close(self, timeout_s):
        """Sends what's left, for at most timeout_s: a collector that's down must not hold up the shutdown."""
        end = time.monotonic() + timeout_s
        threads = [threading.Thread(target=p.shutdown, daemon=True)
                   for p in (self.tracer_provider, self.meter_provider)]
        for t in threads:
            t.start()
        for t in threads:
            t.join(max(0, end - time.monotonic()))


class Handler(BaseHTTPRequestHandler):
    app = None
    timeout = 5                 # a connection that sends nothing is dropped
    server_version, sys_version = "hello", ""

    def __getattr__(self, name):
        if name.startswith("do_"):          # every method gets the same answer
            return self.answer
        raise AttributeError(name)

    def log_message(self, *_args):
        pass                                # the server's own text lines have no trace

    def version_string(self):
        return self.server_version

    def send_error(self, code, message=None, explain=None):
        """A request the server couldn't read."""
        self.close_connection = True
        self.observe("_OTHER", "/*", {}, lambda: code)

    def answer(self):
        path = self.path.split("?", 1)[0]
        if self.headers.get("User-Agent", "").startswith("kube-probe/"):
            self.respond(200, self.app.reply)
            return
        self.observe(self.command if self.command in METHODS else "_OTHER", path if path in ROUTES else "/*",
                     self.headers, lambda: self.work(path))

    def work(self, path):
        if path == "/slow":
            self.app.sleep(1)
        return 500 if path == "/fail" else 200

    def observe(self, method, route, headers, work):
        """Answers with the status work() returns, and records it as one span, one measurement and one line."""
        app, start = self.app, time.perf_counter()
        # Only traceparent: tracestate would carry the caller's own text into the store.
        parent = TraceContextTextMapPropagator().extract({"traceparent": headers.get("traceparent", "")})
        span = app.tracer.start_span(f"{method} {route}", context=parent, kind=SpanKind.SERVER)
        error = None
        try:
            status = work()
        except Exception as e:
            status, error = 500, type(e).__name__
        try:
            self.respond(status, app.reply if status == 200 else f"{status}\n".encode())
        except OSError as e:                # the client left before its answer
            error = error or type(e).__name__
        if status >= 500:
            error = error or str(status)
        taken = time.perf_counter() - start
        seen = {"http.request.method": method, "http.route": route, "http.response.status_code": status}
        if error:
            seen["error.type"] = error
        span.set_attributes(seen)
        if status >= 500:
            span.set_status(StatusCode.ERROR)
        span.end()
        app.duration.record(taken, seen)
        level = "ERROR" if status >= 500 else "WARN" if error or status >= 400 else "INFO"
        app.log(span, level, "request", **seen, duration_ms=round(taken * 1000, 1))

    def respond(self, status, body):
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)


def exporters():
    """The OTLP exporters, or nothing when no collector is configured."""
    if not os.environ.get("OTEL_EXPORTER_OTLP_ENDPOINT"):
        return None, None
    return (OTLPSpanExporter(timeout=EXPORT_TIMEOUT_S),
            PeriodicExportingMetricReader(OTLPMetricExporter(timeout=EXPORT_TIMEOUT_S)))


def build(text, service, span_exporter=None, metric_reader=None, out=sys.stdout):
    resource = Resource.create({"service.name": service})
    # Always sampled, whatever the caller's flag says: the ids on a line must name a span that was exported.
    traces = TracerProvider(sampler=ALWAYS_ON, resource=resource, shutdown_on_exit=False)
    if span_exporter:
        traces.add_span_processor(BatchSpanProcessor(span_exporter))
    metrics = MeterProvider([metric_reader] if metric_reader else [], resource=resource, shutdown_on_exit=False)
    return App(text, service, traces, metrics, out)


def main():
    text = os.environ.get("HELLO_TEXT", "Hello from Continuo")
    service = os.environ.get("OTEL_SERVICE_NAME", "hello")
    app = build(text, service)      # sends nothing: it's here for a crash before the real one is made

    def crashed(error_type, *_rest):
        app.lifecycle("crash", level="ERROR", **{"error.type": error_type.__name__})
        app.close(CLOSE_TIMEOUT_S)

    sys.excepthook = crashed
    app = build(text, service, *exporters())
    threading.excepthook = lambda args: app.lifecycle("crash", level="ERROR",
                                                      **{"error.type": args.exc_type.__name__})
    stop = threading.Event()
    for name in (signal.SIGTERM, signal.SIGINT):
        signal.signal(name, lambda *_: stop.set())
    server = app.serve(int(os.environ.get("HELLO_PORT", "5678")))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    app.lifecycle("startup")
    stop.wait()
    server.shutdown()
    server.drain(DRAIN_TIMEOUT_S)
    server.server_close()
    app.lifecycle("shutdown")
    app.close(CLOSE_TIMEOUT_S)
    return 0


if __name__ == "__main__":
    sys.exit(main())
