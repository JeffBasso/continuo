#!/usr/bin/env bash
# chainsaw.sh <command> [args]: runs continuo's Chainsaw cluster tests on a throwaway cluster. Used by this repo's
# .github/workflows/chainsaw.yml (the full suite on every commit to main) and by the maintainers' own CI, which runs
# the tests of the components a change touches. Each component's tests are its tests/chainsaw/<test>/ folders.
#
#   tools                     flux and chainsaw, at the pins, sha256-checked, into $OUT/bin
#   node-prep                 when the tree has Longhorn: open-iscsi and nfs-common from Ubuntu's archive and iscsid
#                             running, as the bootstrap readies a node (run it before K3s), and room for Longhorn's
#                             disk at /var/lib/longhorn (the runner's /mnt disk when it has one)
#   k3s-stock                 K3s at the pinned version, with its stock config (the kubeconfig in ~/.kube/config);
#                             with no flannel, network policy or kube-proxy when the tree has Cilium
#   cni                       Cilium from this tree (sha256-checked), as the bootstrap applies it; then the node Ready;
#                             with Longhorn in the tree, every node labelled for its default disk, as the bootstrap does
#   flux-install              Flux's install.yaml at the pinned version, sha256-checked; waits for its controllers
#   apply git <sha>           infrastructure/flux/standalone with the continuo GitRepository held at <sha>
#   apply oci <url> <digest>  the same, with an OCIRepository at <url> (an artifact pushed with flux push artifact)
#                             in place of the GitRepository
#   wait                      the source and every Kustomization (but "cluster") Ready at the applied revision;
#                             otherwise records a setup failure
#   test <component>...       every test of each component; records the failed component/check pairs
#   time <label> <cmd>...     runs a command and records its time under <label>
#   summary [minutes]         the times as a table in the run summary; warns over the budget (default: the pin)
#
# Both "apply" forms leave out the Kustomization "cluster": it would reapply the unpinned source.
# Env: PINS (default .github/pins.env), OUT (default $RUNNER_TEMP/chainsaw), RESULT_SHA and RUN_URL (written into
# $OUT/result.json), BREAK (non-empty: the hello check fails on purpose, for the demo).
set -euo pipefail

say() { printf '%s %s\n' "$1" "$2"; }
die() { say '✖' "$*" >&2; exit 1; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PINS="${PINS:-$ROOT/.github/pins.env}"
OUT="${OUT:-${RUNNER_TEMP:-/tmp}/chainsaw}"
STANDALONE="$ROOT/infrastructure/flux/standalone"
CILIUM="$ROOT/infrastructure/cilium/src/install.yaml"
LONGHORN="$ROOT/infrastructure/longhorn/src"
LAYERS=(infrastructure apps platform plugins)
WAIT_SECONDS="${WAIT_SECONDS:-1200}"  # a fresh node pulls every image, and the telemetry stack starts last, in five steps
mkdir -p "$OUT/bin" "$OUT/reports"
export PATH="$OUT/bin:$PATH"
[ -f "$PINS" ] || die "no pins file $PINS"
# The pins file is plain KEY=value lines.
set -a
# shellcheck source=/dev/null
. "$PINS"
set +a

# The result file the workflow reads: the SHA, the run, and either setup=true or the failed checks.
result() {   # result <setup:true|false> <failed-json-array>
  jq -n --arg sha "${RESULT_SHA:-}" --arg run "${RUN_URL:-}" --argjson setup "$1" --argjson failed "$2" \
    '{sha: $sha, run: $run, setup: $setup, failed: $failed}' > "$OUT/result.json"
}

record() { printf '%s\t%s\n' "$1" "$2" >> "$OUT/times.tsv"; }

timed() {    # timed <label> <cmd>...: runs it, records its seconds even when it fails
  local label="$1" start rc=0; shift
  start="$(date +%s)"
  "$@" || rc=$?
  record "$label" "$(( $(date +%s) - start ))"
  return "$rc"
}

# The Kustomizations the standalone entry declares, but "cluster".
expected_kustomizations() {
  kubectl kustomize "$STANDALONE" | awk '
    /^---/ { k = 0; m = 0; next }
    /^kind: / { k = ($2 == "Kustomization"); next }
    /^metadata:/ { m = 1; next }
    /^[^ ]/ { m = 0 }
    m && k && /^  name: / { print $2; m = 0 }
  ' | grep -vx cluster || true
}

cmd_tools() {
  curl -fsSL --retry 3 -o "$OUT/flux.tgz" \
    "https://github.com/fluxcd/flux2/releases/download/${FLUX_VERSION}/flux_${FLUX_VERSION#v}_linux_amd64.tar.gz"
  echo "${FLUX_CLI_SHA256}  $OUT/flux.tgz" | sha256sum -c -
  tar -xzf "$OUT/flux.tgz" -C "$OUT/bin" flux
  curl -fsSL --retry 3 -o "$OUT/chainsaw.tgz" \
    "https://github.com/kyverno/chainsaw/releases/download/${CHAINSAW_VERSION}/chainsaw_linux_amd64.tar.gz"
  echo "${CHAINSAW_SHA256}  $OUT/chainsaw.tgz" | sha256sum -c -
  tar -xzf "$OUT/chainsaw.tgz" -C "$OUT/bin" chainsaw
  if [ -n "${GITHUB_PATH:-}" ]; then echo "$OUT/bin" >> "$GITHUB_PATH"; fi
  flux version --client
  chainsaw version | sed -n 1p
}

cmd_k3s_stock() {
  local net=()
  curl -fsSL --retry 3 -o "$OUT/k3s" "https://github.com/k3s-io/k3s/releases/download/${K3S_VERSION/+/%2B}/k3s"
  echo "${K3S_SHA256}  $OUT/k3s" | sha256sum -c -
  sudo install -m 0755 "$OUT/k3s" /usr/local/bin/k3s
  # Cilium is the network when this tree has it, as on every real cluster: no flannel, network policy or kube-proxy.
  [ ! -f "$CILIUM" ] || net=(--flannel-backend=none --disable-network-policy --disable-kube-proxy)
  # Stock otherwise, Traefik included, as on the VM: the telemetry stack's /signoz route and its TLS run on it.
  sudo systemd-run --unit k3s --property=Delegate=yes /usr/local/bin/k3s server "${net[@]}"
  for _ in $(seq 1 90); do sudo k3s kubectl get --raw /readyz >/dev/null 2>&1 && break; sleep 2; done
  mkdir -p ~/.kube && sudo k3s kubectl config view --raw | tee ~/.kube/config > /dev/null && chmod 0600 ~/.kube/config
  for _ in $(seq 1 90); do [ -n "$(kubectl get nodes -o name 2>/dev/null)" ] && break; sleep 2; done
}

# The network, as the bootstrap installs it before the node can be Ready: this tree's Cilium manifest, checked against
# its SHA256SUMS, applied once; Flux adopts it later. Then the node must be Ready. Without Cilium it only waits.
cmd_cni() {
  local want
  if [ -f "$CILIUM" ]; then
    want="$(grep -E ' [ *]install\.yaml$' "$(dirname "$CILIUM")/SHA256SUMS" | cut -c1-64)"
    echo "$want  $CILIUM" | sha256sum -c -
    kubectl apply --server-side --field-manager=kit-bootstrap -f "$CILIUM" > /dev/null
    kubectl -n kube-system rollout status ds/cilium --timeout=600s
  fi
  kubectl wait --for=condition=Ready node --all --timeout=300s
  # Longhorn makes its default disk only on a labelled node; the bootstrap labels it once the disk is mounted.
  [ ! -d "$LONGHORN" ] || kubectl label node --all node.longhorn.io/create-default-disk=true --overwrite
}

# What Longhorn needs on the host, as the bootstrap's node script installs it: iSCSI for its volumes, NFS for RWX
# volumes and backups. A runner is a fresh VM, so nothing to undo.
cmd_node_prep() {
  [ -d "$LONGHORN" ] || { say '✔' "no Longhorn in this tree; nothing to prepare"; return 0; }
  sudo apt-get update -q
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q open-iscsi nfs-common
  sudo systemctl enable --now iscsid
  sudo mkdir -p /var/lib/longhorn
  longhorn_room
}

# Free space as a whole percentage of the filesystem holding $1.
free_pct() { df --output=avail,size -B1 "$1" | awk 'NR == 2 { printf "%d", $1 * 100 / $2 }'; }

# Longhorn schedules nothing on a disk with less than 25% free (storageMinimalAvailablePercentage), and a hosted
# runner's root disk is about 90% full. A real node gives Longhorn a disk of its own; here it gets the runner's
# separate /mnt disk when there is one (bind-mounted at /var/lib/longhorn), else room made on the root disk by
# removing toolchains these runs never use, and only on a GitHub-hosted runner (never a self-hosted one's).
longhorn_room() {
  local want=40 pct
  pct="$(free_pct /var/lib/longhorn)"
  if [ "$pct" -lt "$want" ] && mountpoint -q /mnt && [ "$(free_pct /mnt)" -ge "$want" ]; then
    sudo mkdir -p /mnt/longhorn
    sudo mount --bind /mnt/longhorn /var/lib/longhorn
    say '✔' "Longhorn's disk: the runner's /mnt, bind-mounted at /var/lib/longhorn"
  elif [ "$pct" -lt "$want" ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ]; then
    # All of it, not just enough to start: the platform's images then take about 20 GB of the same disk.
    local d
    for d in /usr/share/dotnet /usr/local/lib/android /opt/ghc /usr/local/.ghcup /opt/hostedtoolcache /usr/share/swift \
      /usr/lib/jvm /usr/lib/google-cloud-sdk /usr/lib/llvm-16 /usr/lib/llvm-17 /usr/lib/llvm-18 /usr/share/miniconda \
      /usr/local/share/powershell /usr/local/share/chromium /opt/az /opt/google /opt/microsoft /home/linuxbrew; do
      sudo rm -rf "$d" &
    done
    wait
    say '✔' "Longhorn's disk: the root disk, with unused toolchains removed"
  fi
  pct="$(free_pct /var/lib/longhorn)"
  df -h /var/lib/longhorn
  [ "$pct" -ge 25 ] || die "/var/lib/longhorn has ${pct}% free; Longhorn schedules nothing under 25%"
}

cmd_flux_install() {
  curl -fsSL --retry 3 -o "$OUT/flux-install.yaml" \
    "https://github.com/fluxcd/flux2/releases/download/${FLUX_VERSION}/install.yaml"
  echo "${FLUX_INSTALL_SHA256}  $OUT/flux-install.yaml" | sha256sum -c -
  kubectl apply --server-side -f "$OUT/flux-install.yaml" > /dev/null
  kubectl -n flux-system wait --for=condition=Available deploy --all --timeout=300s
}

cmd_apply() {
  local mode="${1:-}" o="$OUT/overlay" rev
  rm -rf "$o" && mkdir -p "$o" && cp -R "$STANDALONE" "$o/base"
  {
    echo 'apiVersion: kustomize.config.k8s.io/v1beta1'
    echo 'kind: Kustomization'
    echo 'resources:'
    echo '  - base'
    [ "$mode" != oci ] || echo '  - oci.yaml'
    echo 'patches:'
    echo '  - patch: |-'
    echo '      $patch: delete'
    echo '      apiVersion: kustomize.toolkit.fluxcd.io/v1'
    echo '      kind: Kustomization'
    echo '      metadata:'
    echo '        name: cluster'
    echo '        namespace: flux-system'
  } > "$o/kustomization.yaml"
  case "$mode" in
    git)
      [[ "${2:-}" =~ ^[0-9a-f]{40}$ ]] || die "apply git: a full 40-character SHA, not '${2:-}'"
      cat >> "$o/kustomization.yaml" <<EOF
  - target:
      kind: GitRepository
      name: continuo
    patch: |-
      - op: add
        path: /spec/ref/commit
        value: $2
EOF
      rev="main@sha1:$2" ;;
    oci)
      [ -n "${2:-}" ] || die "apply oci: the artifact's URL"
      [[ "${3:-}" =~ ^sha256:[0-9a-f]{64}$ ]] || die "apply oci: the artifact's digest, not '${3:-}'"
      cat >> "$o/kustomization.yaml" <<EOF
  - patch: |-
      \$patch: delete
      apiVersion: source.toolkit.fluxcd.io/v1
      kind: GitRepository
      metadata:
        name: continuo
        namespace: flux-system
  - target:
      group: kustomize.toolkit.fluxcd.io
      kind: Kustomization
    patch: |-
      - op: replace
        path: /spec/sourceRef/kind
        value: OCIRepository
EOF
      cat > "$o/oci.yaml" <<EOF
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata:
  name: continuo
  namespace: flux-system
spec:
  interval: 1m
  url: $2
  ref:
    tag: latest
  insecure: true
EOF
      rev="latest@$3" ;;
    *) die "apply: git <sha> or oci <url> <digest>, not '$mode'" ;;
  esac
  kubectl kustomize "$o" > "$OUT/applied.yaml"
  if grep -qE '^  name: cluster$' "$OUT/applied.yaml"; then die "apply: the cluster Kustomization is still in"; fi
  kubectl apply --server-side -f "$OUT/applied.yaml" > /dev/null
  printf '%s\n' "$rev" > "$OUT/revision"
  printf '%s\n' "$mode" > "$OUT/mode"
  say '✔' "applied standalone/, expecting revision $rev"
}

source_kind() { [ "$(cat "$OUT/mode")" = oci ] && echo OCIRepository || echo GitRepository; }

# One pass: is the source and every expected Kustomization Ready at the revision? Prints what isn't.
all_ready() {
  local rev kind ok=0 got n
  rev="$(cat "$OUT/revision")"; kind="$(source_kind | tr 'A-Z' 'a-z')"
  got="$(kubectl -n flux-system get "$kind" continuo \
          -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.artifact.revision}' 2>&1)" || got=missing
  [ "$got" = "True $rev" ] || { echo "source continuo: '$got'"; ok=1; }
  for n in $(expected_kustomizations); do
    got="$(kubectl -n flux-system get kustomization "$n" \
            -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.lastAppliedRevision}' 2>&1)" || got=missing
    [ "$got" = "True $rev" ] || { echo "kustomization $n: '$got'"; ok=1; }
  done
  return "$ok"
}

cmd_wait() {
  local deadline=$(( $(date +%s) + WAIT_SECONDS )) left
  [ -n "$(expected_kustomizations)" ] || { result true '[]'; die "standalone/ declares no Kustomization but cluster"; }
  while :; do
    if left="$(all_ready)"; then say '✔' "Flux reconciled everything at $(cat "$OUT/revision")"; return 0; fi
    [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 5
  done
  printf '%s\n' "$left"
  kubectl -n flux-system get gitrepositories,ocirepositories,kustomizations -o wide || true
  kubectl -n flux-system logs deploy/kustomize-controller --tail=40 || true
  result true '[]'
  die "setup: Flux didn't reconcile everything at $(cat "$OUT/revision") within ${WAIT_SECONDS}s"
}

component_dir() {
  local l
  for l in "${LAYERS[@]}"; do [ -d "$ROOT/$l/$1/src" ] && { printf '%s' "$ROOT/$l/$1"; return 0; }; done
  return 1
}

# The tests' values: the source, the revision, the standalone path, the demo switch, and every postBuild substitute
# the standalone entry sets (HELLO_TEXT and so on), so a test checks what its environment really asked for.
values_file() {
  local subst
  subst="$(kubectl kustomize "$STANDALONE" | awk '
    /^ *substitute:$/ { ind = match($0, /[^ ]/); on = 1; next }
    on { i = match($0, /[^ ]/); if (i <= ind) { on = 0; next }
         k = $0; sub(/^ */, "", k); v = k; sub(/:.*/, "", k); sub(/^[^:]*: */, "", v)
         gsub(/^"|"$/, "", v); print k "\t" v }
  ' | jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {(.[0]): .[1]}) | add // {}')"
  jq -n --arg sourceKind "$(source_kind)" --arg revision "$(cat "$OUT/revision")" --arg standalone "$STANDALONE" \
     --arg break "${BREAK:-}" --argjson subst "$subst" \
     '$subst + {sourceKind: $sourceKind, revision: $revision, standalone: $standalone, break: $break}' \
     > "$OUT/values.json"
}

cmd_test() {
  local failed='[]' comp dir t check log rc start
  [ "$#" -gt 0 ] || die "test: name at least one component"
  values_file
  for comp in "$@"; do
    dir="$(component_dir "$comp")" || die "test: no component $comp"
    start="$(date +%s)"
    for t in "$dir"/tests/chainsaw/*/; do
      [ -f "$t/chainsaw-test.yaml" ] || continue
      check="$(basename "$t")"
      log="$OUT/reports/$comp-$check.log"
      rc=0
      chainsaw test --test-dir "$t" --values "$OUT/values.json" --no-color \
        --assert-timeout 3m --exec-timeout 3m --cleanup-timeout 1m \
        --report-format JSON --report-path "$OUT/reports" --report-name "$comp-$check" 2>&1 | tee "$log" || rc=$?
      if [ "$rc" -ne 0 ]; then
        failed="$(jq --arg c "$comp" --arg k "$check" --arg m "$(tail -n 25 "$log")" \
                    '. + [{component: $c, check: $k, message: $m}]' <<<"$failed")"
        say '✖' "$comp / $check failed"
      else
        say '✔' "$comp / $check passed"
      fi
    done
    record "chainsaw $comp" "$(( $(date +%s) - start ))"
  done
  result false "$failed"
  [ "$(jq length <<<"$failed")" -eq 0 ]
}

cmd_summary() {
  local budget="${1:-${CHAINSAW_BUDGET_MINUTES:-}}" total slow
  [ -f "$OUT/times.tsv" ] || { say '✔' "no times recorded"; return 0; }
  total="$(awk -F'\t' '{ s += $2 } END { print s + 0 }' "$OUT/times.tsv")"
  {
    echo "### Chainsaw run times"
    echo
    echo "| Step | Time |"
    echo "|---|---|"
    awk -F'\t' '{ printf "| %s | %dm %02ds |\n", $1, $2 / 60, $2 % 60 }' "$OUT/times.tsv"
    printf '| **Total** | **%dm %02ds** |\n' $((total / 60)) $((total % 60))
  } | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
  if [ -n "$budget" ] && [ "$total" -gt $((budget * 60)) ]; then
    slow="$(sort -t "$(printf '\t')" -k2,2nr "$OUT/times.tsv" | awk -F'\t' 'NR <= 3 { printf "%s%s %ds", (NR > 1 ? ", " : ""), $1, $2 }')"
    echo "::warning::The Chainsaw run took $((total / 60))m $((total % 60))s, over its ${budget}-minute budget. Slowest: $slow"
    printf '\n**Over budget:** %dm %02ds against %s minutes. Slowest: %s\n' $((total / 60)) $((total % 60)) "$budget" "$slow" \
      >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  fi
}

main() {
  local c="${1:-}"; shift || true
  case "$c" in
    tools)        timed "tools" cmd_tools ;;
    node-prep)    timed "node prepared" cmd_node_prep ;;
    k3s-stock)    timed "K3s up" cmd_k3s_stock ;;
    cni)          timed "Cilium up" cmd_cni ;;
    flux-install) timed "Flux installed" cmd_flux_install ;;
    apply)        timed "applied" cmd_apply "$@" ;;
    wait)         timed "reconciled (all Ready)" cmd_wait ;;
    test)         cmd_test "$@" ;;
    time)         local label="${1:-}"; shift || true; [ "$#" -gt 0 ] || die "time <label> <cmd>..."; timed "$label" "$@" ;;
    summary)      cmd_summary "$@" ;;
    *) die "usage: chainsaw.sh tools|node-prep|k3s-stock|cni|flux-install|apply|wait|test|time|summary" ;;
  esac
}

main "$@"
