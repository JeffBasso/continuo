#!/usr/bin/env bash
# image.sh <image>: runs the hello image the way the cluster does (read-only, no capabilities, not root, 96 MiB) and
# checks the replies, the log lines, the memory it needs and that it stops when told to. Nothing listens at the
# collector's address, so this is also how it behaves with the collector down.
set -euo pipefail
image="${1:?usage: image.sh <image>}"
die() { echo "✖ $*" >&2; docker logs "$id" >&2 || true; exit 1; }

id="$(docker run -d --read-only --cap-drop ALL --security-opt no-new-privileges --memory 96m --memory-swap 96m \
        -p 127.0.0.1::5678 -e HELLO_TEXT='Hello from the image test' \
        -e OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:9 "$image")"
trap 'docker rm -f "$id" > /dev/null' EXIT
url="http://$(docker port "$id" 5678/tcp | head -n 1)"

for _ in $(seq 1 60); do curl -fsS -o /dev/null -A kube-probe/test "$url/" 2> /dev/null && break; sleep 0.5; done
got="$(curl -fsS "$url/")" || die "no answer"
[ "$got" = 'Hello from the image test' ] || die "answered '$got'"
code="$(curl -sS -o /dev/null -w '%{http_code}' "$url/fail")"
[ "$code" = 500 ] || die "/fail answered $code"
for _ in $(seq 1 200); do curl -fsS -o /dev/null "$url/"; done
echo "✔ answers; memory after 200 requests: $(docker stats --no-stream --format '{{.MemUsage}}' "$id")"

# A client that never finishes its request must not hold up the stop.
exec 3<> "/dev/tcp/127.0.0.1/${url##*:}"; printf 'GET / HT' >&3
docker stop -t 20 "$id" > /dev/null
state="$(docker inspect --format '{{.State.ExitCode}} {{.State.OOMKilled}}' "$id")"
[ "$state" = '0 false' ] || die "ended with '$state' (exit code, out of memory), not '0 false'"

# startup, 1 + 1 + 200 requests, shutdown; every line JSON with ids, and nothing on stderr.
docker logs "$id" 2> /dev/null | jq -se '
  length == 204 and .[0].event == "startup" and .[-1].event == "shutdown"
  and all(.[]; (.trace_id | test("^[0-9a-f]{32}$")) and (.span_id | test("^[0-9a-f]{16}$")) and .trace_id != ("0" * 32))
' > /dev/null || die "the log lines aren't what they should be"
[ -z "$(docker logs "$id" 2>&1 > /dev/null)" ] || die "it wrote to stderr"
echo "✔ 204 log lines, each with a trace and a span; stopped cleanly"
