# longhorn

The cluster's persistent volumes: [Longhorn](https://longhorn.io) 1.13.0 on the node's own Longhorn disk, with
in-cluster snapshots every hour and backups ready to turn on. It is the default StorageClass, `longhorn`; K3s's
`local-path` stays for the volumes that already use it, but is no longer the default.

## What's here
- `src/crds/`: the CSI snapshot API Longhorn's VolumeSnapshots use, which K3s doesn't ship: external-snapshotter
  v8.7.1's three VolumeSnapshot CRDs and its snapshot-controller, copied byte for byte, with the controller at one
  replica and v8.7.1 by digest.
- `src/release/`: the `longhorn-system` namespace (Pod Security `privileged`: Longhorn's manager works on the node's
  disks and iSCSI), the chart's HelmRepository, and the HelmRelease: chart 1.13.0, every image by digest, one of each
  controller, the V1 engine only, a disk only on a labelled node, 10 % of the disk kept free, no ingress.
- `src/jobs/`: RecurringJobs `snapshot-hourly` and `backup-daily`, the VolumeSnapshotClass `longhorn-snapshot`
  (Longhorn snapshots, not backups), and K3s's `local-path` StorageClass with `is-default-class: "false"`.
- `src/SHA256SUMS`: every file under `src/`; `tests/check-sums.sh` checks it.
- `tests/vendor.sh`: checks the copied files against upstream at the pinned versions, and the chart's digest.
- `tests/measure-memory.sh`: Longhorn's memory on a running cluster (below).

## Flux
`infrastructure/flux/standalone` applies it in three Kustomizations, each after the one before:
`longhorn-crds` (`src/crds`, never pruned), `longhorn` (`src/release`, never pruned, after `cilium`) and
`longhorn-jobs` (`src/jobs`). A private repo's `clusters/<env>` holds the same three with its own values.

## Values
| Value | Kustomization | Default | What it is |
|---|---|---|---|
| `LONGHORN_REPLICAS` | `longhorn` | `1` | Each volume's replica count: 1 on one node, 2 or 3 on more |
| `LONGHORN_SNAPSHOT_CRON` | `longhorn-jobs` | `0 * * * *` | When every volume gets a snapshot |
| `LONGHORN_SNAPSHOT_KEEP` | `longhorn-jobs` | `24` | How many snapshots each volume keeps |
| `LONGHORN_BACKUP_CRON` | `longhorn-jobs` | `0 3 * * *` | When volumes in the backup group are backed up |
| `LONGHORN_BACKUP_KEEP` | `longhorn-jobs` | `14` | How many backups each volume keeps |
| `LONGHORN_BACKUP_GROUP` | `longhorn-jobs` | `backup-off` | The backup job's group: `backup-off` (no volume is in it) until a backup target exists, then `default` |

## The node
Longhorn makes its disk only on a node labelled `node.longhorn.io/create-default-disk=true`, at
`/var/lib/longhorn`. The bootstrap gives each node a disk of its own for it, mounts it there, installs `open-iscsi`
and `nfs-common`, and labels the node only once the disk is mounted, so Longhorn never writes to the OS disk.
The label only controls where Longhorn makes a disk the first time; it changes nothing later.

## Its UI
No ingress: `kubectl -n longhorn-system port-forward svc/longhorn-frontend 8080:80`, then <http://localhost:8080>.

## Memory
The limit is a mean idle working set of 1 GiB or less for every Longhorn container together, with one volume
attached. `tests/measure-memory.sh [minutes]` samples it through the metrics API and prints each container's mean
and peak, the total, and PASS or FAIL. A snapshot and restore is measured on its own run, for the peak.

## Upgrading
A pull request that changes the chart version and every image digest in `src/release/helmrelease.yaml`, the chart
digest in `tests/vendor.sh`, and `src/SHA256SUMS`, together. CI checks them against upstream and runs the tests on a
throwaway K3s. A snapshotter upgrade is the same with `vendor.sh --update`.
