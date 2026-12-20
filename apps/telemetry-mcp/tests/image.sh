#!/usr/bin/env bash
# image.sh <image>: runs the telemetry MCP the way the cluster does (read-only, no capabilities, not root, 128 MiB)
# against ClickHouse with SigNoz's own tables, and asks it every reading question. ClickHouse and the migrator are the
# ones infrastructure/observability pins, so an upgrade whose tables break a query stops here. SigNoz itself isn't
# running: the tools that need it must say so and no more.
set -euo pipefail
image="${1:?usage: image.sh <image>}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
release="$here/../../../infrastructure/observability/src/release/helmrelease.yaml"
run="telemetry-mcp-test-$$"; dir="$(mktemp -d)"
die() { echo "✖ $*" >&2; docker logs "$run-mcp" 2>&1 | tail -n 20 >&2 || true; exit 1; }
trap 'docker rm -f "$run-mcp" "$run-ch" > /dev/null 2>&1 || true; docker network rm "$run" > /dev/null 2>&1 || true; rm -rf "$dir"' EXIT

clickhouse="docker.io/clickhouse/clickhouse-server@sha256:$(sed -n '/clickhouse-server@sha256/{n;s/.*tag: "\([0-9a-f]\{64\}\)".*/\1/p}' "$release")"
collector="docker.io/signoz/signoz-otel-collector:$(sed -n '/signoz-otel-collector$/{n;s/.*tag: "\(v[^"]*@sha256:[0-9a-f]\{64\}\)".*/\1/p}' "$release")"
[[ "$clickhouse" =~ @sha256:[0-9a-f]{64}$ && "$collector" =~ :v[0-9.]+@sha256:[0-9a-f]{64}$ ]] || die "no pins in $release"

docker network create "$run" > /dev/null
docker run -d --name "$run-ch" --network "$run" --hostname clickhouse --network-alias clickhouse -p 127.0.0.1::8123 \
  -e CLICKHOUSE_USER=admin -e CLICKHOUSE_PASSWORD=admin -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
  -v "$here/clickhouse.xml:/etc/clickhouse-server/config.d/test.xml:ro" \
  -v "$here/clickhouse-users.xml:/etc/clickhouse-server/users.d/test.xml:ro" "$clickhouse" > /dev/null
chq() { docker exec -i "$run-ch" clickhouse-client --user admin --password admin --multiquery "$@"; }
for _ in $(seq 1 60); do chq -q "SELECT count() FROM system.zookeeper WHERE path = '/'" > /dev/null 2>&1 && break; sleep 1; done
for step in bootstrap "sync up" "async up"; do
  # shellcheck disable=SC2086  # two words on purpose
  docker run --rm --network "$run" "$collector" migrate $step --timeout 5m --clickhouse-cluster cluster \
    --clickhouse-replication=false --clickhouse-dsn "tcp://clickhouse:9000?username=admin&password=admin" \
    > "$dir/migrate.log" 2>&1 || { tail -n 30 "$dir/migrate.log" >&2; docker logs "$run-ch" 2>&1 | tail -n 20 >&2; die "migrate $step failed"; }
done
chq < "$here/seed.sql"
echo "✔ ClickHouse has SigNoz's tables and the test rows"

# The account: it can't change its limits, write, or read anything else, and too big a question is an error.
ch="http://$(docker port "$run-ch" 8123/tcp | head -n 1)"
reader() { curl -sS -o /dev/null -w '%header{X-ClickHouse-Exception-Code}' -H 'X-ClickHouse-User: telemetry_reader' \
             -H 'X-ClickHouse-Key: reader' --data-binary "$2" "$ch/$1"; }
[ "$(reader '' 'SELECT count() FROM signoz_logs.distributed_logs_v2')" = '' ] || die "the account can't read the logs"
[ "$(reader '?max_execution_time=99' 'SELECT 1')" = 164 ] || die "the account changed a limit"
[ "$(reader '' 'SELECT number FROM numbers(5000)')" = 396 ] || die "5,000 rows weren't refused"
for q in 'SELECT * FROM system.users' 'SELECT * FROM signoz_analytics.schema_migrations_v2' 'DROP TABLE signoz_logs.logs_v2' \
         "INSERT INTO signoz_logs.logs_v2 (body) VALUES ('x')"; do
  [ -n "$(reader '' "$q")" ] || die "the account could run: $q"
done
echo "✔ the account only reads, within its limits"

mkdir "$dir/secrets"; printf test-token > "$dir/secrets/token"; printf reader > "$dir/secrets/clickhouse-password"
printf no-key > "$dir/secrets/signoz-key"; chmod -R a+rX "$dir"
docker run -d --name "$run-mcp" --network "$run" --read-only --cap-drop ALL --security-opt no-new-privileges \
  --memory 128m --memory-swap 128m -p 127.0.0.1::8080 -v "$dir/secrets:/secrets:ro" -e SECRETS_DIR=/secrets \
  -e CLICKHOUSE_URL=http://clickhouse:8123 -e SIGNOZ_URL=http://127.0.0.1:9/signoz \
  -e PUBLIC_URL=https://telemetry.example/signoz -e TEMPLATES_DIR=/none \
  -e OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:9 "$image" > /dev/null
url="http://$(docker port "$run-mcp" 8080/tcp | head -n 1)"
for _ in $(seq 1 60); do curl -fsS -o /dev/null "$url/healthz" 2> /dev/null && break; sleep 0.5; done

code() { curl -sS -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' "$@" "$url/telemetry"; }
ping='{"jsonrpc":"2.0","id":1,"method":"ping"}'
[ "$(code -d "$ping")" = 401 ] || die "it answered without a token"
[ "$(code -H 'Authorization: Bearer wrong' -d "$ping")" = 401 ] || die "it answered a wrong token"
[ "$(code -H 'Authorization: Bearer test-token' -d "$ping")" = 200 ] || die "it refused the token"

# ask <tool> <arguments> <text its reply must hold>...  A wrong reply is counted, so one run shows every one.
wrong=0
ask() {
  local tool="$1" body reply; body="$(jq -cn --arg t "$1" --argjson a "$2" '{jsonrpc:"2.0",id:1,method:"tools/call",params:{name:$t,arguments:$a}}')"
  curl -sS -H 'Authorization: Bearer test-token' -H 'Content-Type: application/json' -d "$body" "$url/telemetry" > "$dir/reply"
  reply="$(jq -r '.result.content[0].text' "$dir/reply")"; shift 2
  [ "$(printf %s "$reply" | wc -c)" -le 2048 ] || { echo "✖ $tool answered more than 2 KB" >&2; wrong=$((wrong+1)); return 0; }
  for want in "$@"; do [[ "$reply" == *"$want"* ]] || { echo "✖ $tool didn't say '$want': $(cat "$dir/reply")" >&2; wrong=$((wrong+1)); return 0; }; done
  echo "✔ $tool"
}
trace=a1b2c3d4e5f60718293a4b5c6d7e8f90
ask telemetry_status '{}' hello logs traces metrics
ask top_errors '{"window":"1h"}' hello http_5xx "$trace" crash_loop health_check_failed
[[ "$(jq -r '.result.content[0].text' "$dir/reply" | grep -c "$trace")" = 1 ]] || die "top_errors counted the request twice"
ask top_errors '{"window":"1h","service":"nothing"}' list_names
ask search '{"signal":"logs","filters":[{"field":"namespace","op":"=","value":"demo"}]}' 'Back-off'
ask search '{"signal":"traces","filters":[{"field":"service","op":"=","value":"hello"}],"group_by":"http.route"}' /fail
ask search '{"signal":"logs","filters":[{"field":"body","op":"contains","value":"back-OFF"}]}' demo
ask trace_summary "{\"trace_id\":\"$trace\"}" 'GET /fail' 'GET /' ERROR
ask metric_summary '{"name":"k8s.pod.memory.usage","filters":[{"field":"k8s.namespace.name","op":"=","value":"hello"}]}' 1090
ask metric_summary '{"name":"demo.requests"}' 100
for kind in services metrics namespaces fields; do ask list_names "{\"kind\":\"$kind\"}" ; done
ask list_names '{"kind":"metrics","contains":"memory"}' k8s.pod.memory.usage
ask list_views '{}' SigNoz
[ "$wrong" = 0 ] || die "$wrong replies were wrong"

for _ in $(seq 1 200); do code -H 'Authorization: Bearer test-token' -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"top_errors","arguments":{}}}' > /dev/null; done
echo "✔ memory after 200 more calls: $(docker stats --no-stream --format '{{.MemUsage}}' "$run-mcp")"
docker stop -t 20 "$run-mcp" > /dev/null
state="$(docker inspect --format '{{.State.ExitCode}} {{.State.OOMKilled}}' "$run-mcp")"
[ "$state" = '0 false' ] || die "ended with '$state' (exit code, out of memory), not '0 false'"
docker logs "$run-mcp" 2> /dev/null | jq -se 'length > 200 and .[0].event == "startup" and .[-1].event == "shutdown"
  and all(.[]; .trace_id | test("^[0-9a-f]{32}$"))' > /dev/null || die "the log lines aren't what they should be"
! docker logs "$run-mcp" 2>&1 | grep -qE "test-token|reader|$trace" || die "a secret or an argument is in its log"
echo "✔ stopped cleanly; no secret and no argument in its log"
