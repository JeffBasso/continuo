# kyverno

The cluster's policy engine, in audit mode: [Kyverno](https://kyverno.io) 1.20.0 checks every pod against the Pod
Security Standards and three best-practice rules, writes what it finds to policy reports, and blocks nothing. Pod
Security Admission still enforces `restricted`; Kyverno adds a report row for each control (with its NIST 800-53 ID
where the match is plain), a background scan of what is already running, the image and resource checks Pod Security
doesn't have, and a record that stays.

## What's here
- `src/install/`: Kyverno's release `install.yaml`, byte for byte, and `kustomization.yaml`, this cluster's settings
  as patches: every image by digest, one replica of each controller (admission, background, reports), no cleanup
  controller (its Deployment and Services; its RBAC stays, unused), `--forceFailurePolicyIgnore=true`, and the five
  system namespaces (below) left out of the webhooks and the controllers' resource filters.
- `src/policies/`: 21 `ValidatingPolicy`s, copied byte for byte from
  [kyverno/policies](https://github.com/kyverno/policies) at `39ad3cebdfcd9da4cd8129f36ae9b0f4016d5d27` into
  `library/`, with patches: `validationActions: [Audit]`, `failurePolicy: Ignore`, the namespace selector, and the
  NIST tag.
- `src/SHA256SUMS`: every file under `src/`; `tests/check-sums.sh` checks it.
- `tests/vendor.sh`: checks `install.yaml`, the image digests and the library files against upstream at the pinned
  versions. Needs the network.
- `tests/policy-tests.sh`: the offline tests (below).
- `tests/chainsaw/`: the cluster tests.
- `tests/measure-memory.sh`: Kyverno's memory on a running cluster.

## Flux
`infrastructure/flux/standalone` applies it in two Kustomizations: `kyverno` (`src/install`, after `cilium`, waits for
it to be ready) and then `kyverno-policies` (`src/policies`), so the policy types exist before any policy. A private
repo's `clusters/<env>` holds the same two.

## Never blocks, and never in the way
- Every policy is audit only (`validationActions: [Audit]`) and fails open (`failurePolicy: Ignore`), and the
  admission controller forces every webhook it registers to `Ignore`. If Kyverno is down or slow, everything is
  admitted; the background scan reports it later.
- `kube-system`, `kube-public`, `kube-node-lease`, `flux-system` and `kyverno` are left alone: by the webhooks' namespace
  selector, by the controllers' resource filters, and by each policy's own namespace selector (which the background
  scan also obeys). Flux, Cilium and Kyverno can always repair themselves. Everything else is in scope, Longhorn's
  `longhorn-system` included: it is Pod Security `privileged` on purpose, and its fail rows are the record of that.
- Kyverno's own pods meet Pod Security `restricted`; its namespace is never exempted.

## The policies
Every control of the Pod Security Standards (Kubernetes 1.37), once, and three best-practice rules. A NIST 800-53 ID
is given only where the control matches plainly; the rest have none, rather than a guess.

| Control | Level | Policy | NIST 800-53 | Why that ID |
|---|---|---|---|---|
| HostProcess | baseline | `disallow-host-process` | AC-6 | a host process runs with the node's privileges |
| Host Namespaces | baseline | `disallow-host-namespaces` | SC-39 | sharing the host's PID, IPC or network breaks process isolation |
| Privileged Containers | baseline | `disallow-privileged-containers` | AC-6 | least privilege |
| Capabilities | baseline | `disallow-capabilities` | AC-6 | least privilege |
| HostPath Volumes | baseline | `disallow-host-path` | | |
| Host Ports | baseline | `disallow-host-ports` | | |
| Host Probes / Lifecycle Hooks | baseline | `disallow-host-probes` | | |
| AppArmor | baseline | `restrict-apparmor-profiles` | AC-3(3) | AppArmor is mandatory access control |
| SELinux | baseline | `disallow-selinux` | AC-3(3) | SELinux is mandatory access control |
| /proc Mount Type | baseline | `disallow-proc-mount` | | |
| Seccomp | baseline | `restrict-seccomp` | CM-7 | a syscall filter is least functionality |
| Sysctls | baseline | `restrict-sysctls` | | |
| Volume Types | restricted | `restrict-volume-types` | | |
| Privilege Escalation | restricted | `disallow-privilege-escalation` | AC-6 | least privilege |
| Running as Non-root | restricted | `require-run-as-nonroot` | AC-6 | least privilege |
| Running as Non-root user | restricted | `require-run-as-non-root-user` | AC-6 | least privilege |
| Seccomp | restricted | `restrict-seccomp-strict` | CM-7 | a syscall filter is least functionality |
| Capabilities | restricted | `disallow-capabilities-strict` | AC-6 | least privilege |
| No `:latest` tag | best practice | `disallow-latest-tag` | CM-2 | a mutable tag isn't a baseline configuration |
| Images by digest | best practice | `require-image-checksum` | SI-7 | a digest proves the image's integrity |
| Requests and limits | best practice | `require-requests-limits` | SC-6 | resource availability |

The tag is the annotation `kit.basso/nist-800-53` on each policy. `restrict-sysctls` allows upstream's five safe
sysctls; Kubernetes now allows a few more (the `net.ipv4.tcp_keepalive_*` group and others), so a pod using those is
reported here and admitted by Pod Security.

Every policy is the library's CEL version. Upstream's migration audit (kyverno/policies@2716f4a2,
`.github/legacy-policy-migration.json`) once listed gaps in six of them; at the pinned commit each is closed, and
`tests/policies/kit/` holds a case for each so a regression fails.

## The offline tests
`tests/policy-tests.sh` (kubectl, python3 and the pinned `kyverno` CLI, downloaded and checked when `KYVERNO` isn't set)
renders `src/policies` as the cluster gets it, checks each policy is audit only, fails open, scans in the background and
leaves the five namespaces alone, and then runs:
1. upstream's own `kyverno test` cases for every policy (its `.kyverno-test*` folders in kyverno/policies at the pinned
   commit, downloaded; `POLICIES_DIR=<an unpacked copy>` to use one); a policy without them fails the run;
2. this component's cases (`tests/policies/kit/<policy>/<case>/`);
3. one pod breaking every rule (`tests/policies/kit/all/everything-wrong.yaml`): every policy must fail it in
   `default`, and no policy may report it in any of the five excluded namespaces.

## Reading the reports
`kubectl get policyreport -A` (one report per resource, named by its UID; `-o yaml` for the results) and
`kubectl get clusterpolicyreport`, or through the k8s MCP. A result names the policy, `pass` or `fail`, and the
message; the policy's `kit.basso/nist-800-53` annotation gives the control.

## Break-glass
Kyverno blocks nothing, so nothing needs it out of the way. To silence it anyway: suspend `kyverno-policies`
(`flux suspend kustomization kyverno-policies`) and delete the policies, or remove one policy from
`src/policies/kustomization.yaml` through a pull request (Flux prunes it).

## Upgrading
A pull request that changes `KYVERNO`, `INSTALL_SHA256`, `CLI_SHA256` and the four digests in `tests/vendor.sh`,
`src/install/install.yaml` and the digests in `src/install/kustomization.yaml`, and `src/SHA256SUMS`, together; the
library is `POLICIES` and `vendor.sh --update`. The admission controller's argument patch tests the argument it
replaces, so an upgrade that moves it fails to build. CI checks everything against upstream and runs both test sets.

## Memory
`tests/measure-memory.sh [minutes]` samples every Kyverno container's working set through the metrics API and prints
each one's mean and peak and the total.
