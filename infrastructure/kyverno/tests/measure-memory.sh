#!/usr/bin/env bash
# measure-memory.sh [minutes] [seconds-between]: Kyverno's memory on a running cluster. Samples the working set of every
# container in the kyverno namespace through the metrics API (kubectl top) every 30 s for 30 minutes by default, then
# prints each container's mean and peak and the total's mean and peak, in MiB. Measure once after the first
# background scan and again a day later. Needs kubectl with the cluster's kubeconfig and metrics-server (K3s has it).
set -euo pipefail
minutes="${1:-30}"; every="${2:-30}"
samples=$(( minutes * 60 / every )); [ "$samples" -ge 1 ] || samples=1
tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT

mib() { case "$1" in *Gi) echo $(( ${1%Gi} * 1024 )) ;; *Mi) echo "${1%Mi}" ;; *Ki) echo $(( ${1%Ki} / 1024 )) ;; *) echo 0 ;; esac; }

for i in $(seq 1 "$samples"); do
  kubectl top pod -n kyverno --containers --no-headers 2>/dev/null | while read -r pod container _cpu mem; do
    # One line per sample and container: the sample, the container (its pod's name without the hash), MiB.
    printf '%s\t%s/%s\t%s\n' "$i" "$(printf '%s' "$pod" | sed -E 's/-[a-z0-9]{8,10}-[a-z0-9]{5}$//; s/-[a-z0-9]{5}$//')" "$container" "$(mib "$mem")"
  done >> "$tmp"
  [ "$i" -lt "$samples" ] && sleep "$every"
done
[ -s "$tmp" ] || { echo "✖ the metrics API returned nothing (is metrics-server running?)" >&2; exit 1; }

echo "Kyverno's working set over $samples samples, $every s apart (MiB)"
awk -F'\t' '
  { sum[$2] += $3; n[$2]++; if ($3 > peak[$2]) peak[$2] = $3; tot[$1] += $3 }
  END {
    printf "%-60s %8s %8s\n", "container", "mean", "peak"
    for (c in sum) printf "%-60s %8.0f %8d\n", c, sum[c] / n[c], peak[c]
    for (s in tot) { t += tot[s]; k++; if (tot[s] > tp) tp = tot[s] }
    printf "%-60s %8.0f %8d\n", "TOTAL", t / k, tp
  }' "$tmp"
