#!/usr/bin/env bash
# measure-memory.sh [minutes] [seconds-between]: Longhorn's memory on a running cluster, for the limit its README
# gives (mean idle working set of every Longhorn container, 1 GiB or less). Samples the working set of every
# container in longhorn-system, and kube-system's snapshot-controller, through the metrics API (kubectl top) every
# 30 s for 30 minutes by default, then prints each container's mean and peak and the total's mean and peak.
# Measure idle with one volume attached; measure a snapshot and restore (the snapshot-restore test) on its own run,
# for the peak. Needs kubectl with the cluster's kubeconfig and metrics-server (K3s has it).
set -euo pipefail
minutes="${1:-30}"; every="${2:-30}"
samples=$(( minutes * 60 / every )); [ "$samples" -ge 1 ] || samples=1
tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT

mib() { case "$1" in *Gi) echo $(( ${1%Gi} * 1024 )) ;; *Mi) echo "${1%Mi}" ;; *Ki) echo $(( ${1%Ki} / 1024 )) ;; *) echo 0 ;; esac; }

for i in $(seq 1 "$samples"); do
  { kubectl top pod -n longhorn-system --containers --no-headers
    kubectl top pod -n kube-system --containers --no-headers -l app.kubernetes.io/name=snapshot-controller
  } 2>/dev/null | while read -r pod container _cpu mem; do
    # One line per sample and container: the sample, the container (its pod's name without the hash), MiB.
    printf '%s\t%s/%s\t%s\n' "$i" "$(printf '%s' "$pod" | sed -E 's/-[a-z0-9]{8,10}-[a-z0-9]{5}$//; s/-[a-z0-9]{5}$//')" "$container" "$(mib "$mem")"
  done >> "$tmp"
  [ "$i" -lt "$samples" ] && sleep "$every"
done
[ -s "$tmp" ] || { echo "✖ the metrics API returned nothing (is metrics-server running?)" >&2; exit 1; }

echo "Longhorn's working set over $samples samples, $every s apart (MiB)"
awk -F'\t' '
  { sum[$2] += $3; n[$2]++; if ($3 > peak[$2]) peak[$2] = $3; tot[$1] += $3 }
  END {
    printf "%-60s %8s %8s\n", "container", "mean", "peak"
    for (c in sum) printf "%-60s %8.0f %8d\n", c, sum[c] / n[c], peak[c]
    for (s in tot) { t += tot[s]; k++; if (tot[s] > tp) tp = tot[s] }
    printf "%-60s %8.0f %8d\n", "TOTAL", t / k, tp
    printf "%s: the mean total is %.0f MiB against the 1024 MiB limit\n", (t / k <= 1024 ? "PASS" : "FAIL"), t / k
  }' "$tmp"
