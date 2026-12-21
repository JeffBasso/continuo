#!/usr/bin/env bash
# measure-memory.sh [minutes] [seconds-between]: the telemetry stack's memory on a running cluster, for the capacity
# test. Every 15 s for 10 minutes by default it samples each container's working set through the metrics API (kubectl
# top) and ClickHouse's from its own cgroup, which shows a peak the metrics API can miss. Then it prints each container's
# mean, peak and limit, the total, the node, and whether anything restarted or was OOM-killed meanwhile. It fails when a
# container restarted, or ClickHouse peaked at 90% of its limit or more.
# Needs kubectl with the cluster's kubeconfig (KUBECONFIG) and metrics-server (K3s has it).
set -euo pipefail
minutes="${1:-10}"; every="${2:-15}"
samples=$(( minutes * 60 / every )); [ "$samples" -ge 1 ] || samples=1
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
NAMESPACES="observability observability-agent"
CH=chi-signoz-clickhouse-cluster-0-0-0

mib() { case "$1" in *Gi) echo $(( ${1%Gi} * 1024 )) ;; *Mi) echo "${1%Mi}" ;; *Ki) echo $(( ${1%Ki} / 1024 )) ;; *) echo 0 ;; esac; }
short() { printf '%s' "$1" | sed -E 's/-[a-z0-9]{8,10}-[a-z0-9]{5}$//; s/-[a-z0-9]{5}$//'; }
# <namespace> <pod> <container> <restarts> <why it last stopped>, for the whole cluster: a neighbor counts too
states() {
  kubectl get pods -A -o jsonpath='{range .items[*]}{@.metadata.namespace}{" "}{@.metadata.name}{range @.status.containerStatuses[*]}{"|"}{.name}{" "}{.restartCount}{" "}{.lastState.terminated.reason}{end}{"\n"}{end}' |
    awk -F'|' '{ for (i = 2; i <= NF; i++) print $1, $i }' | sort
}

states > "$tmp/before"
for i in $(seq 1 "$samples"); do
  for ns in $NAMESPACES; do
    kubectl top pod -n "$ns" --containers --no-headers 2>/dev/null | while read -r pod container _cpu mem; do
      printf '%s\t%s/%s\t%s\n' "$i" "$(short "$pod")" "$container" "$(mib "$mem")"
    done
  done >> "$tmp/pods" || true       # one failed answer loses a sample, not the run
  kubectl -n observability exec "$CH" -c clickhouse -- sh -c 'echo now $(cat /sys/fs/cgroup/memory.current); cat /sys/fs/cgroup/memory.stat' 2>/dev/null |
    awk '$1 == "now" { c = $2 } $1 == "inactive_file" { f = $2 } $1 == "anon" { a = $2 }
      END { if (c) printf "%d %d\n", (c - f) / 1048576, a / 1048576 }' >> "$tmp/ch" || true
  kubectl top node --no-headers 2>/dev/null | awk '{ print $4 }' | while read -r m; do mib "$m"; done >> "$tmp/node" || true
  [ "$i" -lt "$samples" ] && sleep "$every"
done
[ -s "$tmp/pods" ] || { echo "✖ the metrics API returned nothing (is metrics-server running?)" >&2; exit 1; }
states > "$tmp/after"

for ns in $NAMESPACES; do
  kubectl -n "$ns" get pods -o jsonpath='{range .items[*]}{@.metadata.name}{range @.spec.containers[*]}{"|"}{.name}{" "}{.resources.limits.memory}{end}{"\n"}{end}'
done | while IFS='|' read -r pod rest; do
  printf '%s\n' "$rest" | tr '|' '\n' | while read -r c limit; do
    printf '%s/%s\t%s\n' "$(short "$pod")" "$c" "$(mib "${limit:-0}")"
  done
done | sort -u > "$tmp/limits"

echo "The telemetry stack's working set over $samples samples, $every s apart (MiB)"
awk -F'\t' '
  FNR == NR { limit[$1] = $2; next }
  { sum[$2] += $3; n[$2]++; if ($3 > peak[$2]) peak[$2] = $3; tot[$1] += $3 }
  END {
    printf "%-74s %6s %6s %6s\n", "container", "mean", "peak", "limit"
    for (c in sum) printf "%-74s %6.0f %6d %6s\n", c, sum[c] / n[c], peak[c], limit[c]
    for (s in tot) { t += tot[s]; k++; if (tot[s] > tp) tp = tot[s] }
    printf "%-74s %6.0f %6d\n", "TOTAL", t / k, tp
  }' "$tmp/limits" "$tmp/pods"
awk '{ s += $1; if ($1 > p) p = $1 } END { if (NR) printf "the node: mean %.0f, peak %d MiB in use\n", s / NR, p; else print "the node: no samples" }' "$tmp/node"

failed=0
limit="$(awk -F'\t' '$1 ~ /clickhouse-cluster.*\/clickhouse$/ { print $2; exit }' "$tmp/limits")"
if [ -s "$tmp/ch" ] && [ "${limit:-0}" -gt 0 ]; then
  awk -v limit="$limit" '
    { if ($1 > p) p = $1; if ($2 > a) a = $2; s += $1 }
    END {
      share = 100 * p / limit
      printf "%s: ClickHouse (its cgroup) mean %.0f, peak %d of %d MiB, %.0f%%, under 90%% wanted; its own memory peaked at %d\n", (share < 90 ? "PASS" : "FAIL"), s / NR, p, limit, share, a
      exit (share < 90 ? 0 : 1)
    }' "$tmp/ch" || failed=1
else
  echo "FAIL: couldn't read ClickHouse's cgroup or its limit"; failed=1
fi
# A pod that came or went (a Job, a load pod) isn't a restart: compare only the containers in both lists.
if awk '{ k = $1 " " $2 " " $3 } FNR == NR { was[k] = $4; next } (k in was) && $4 != was[k] { print "FAIL: restarted: " $0; bad = 1 }
        (k in was) && $5 == "OOMKilled" && $4 != was[k] { print "FAIL: OOMKilled: " k } END { exit bad }' "$tmp/before" "$tmp/after"; then
  echo "PASS: no container in the cluster restarted"
else
  failed=1
fi
exit "$failed"
