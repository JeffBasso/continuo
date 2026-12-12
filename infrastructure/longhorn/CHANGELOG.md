# Changelog: longhorn

Releases are tagged `longhorn-v<n>`.

## Unreleased
- First release: Longhorn 1.13.0 from its chart, every image by digest, sized for one node; external-snapshotter
  v8.7.1's CRDs and snapshot-controller; hourly snapshots kept 24 and a daily backup job, off until a backup target
  exists; the `longhorn-snapshot` VolumeSnapshotClass; K3s's `local-path` no longer the default class.
- Cluster tests `tests/chainsaw/installed` (the release is Ready, `longhorn` is the only default class, every node
  has a schedulable disk at /var/lib/longhorn), `snapshot-restore` (a file comes back from a VolumeSnapshot after it
  was overwritten) and `schedule` (the recurring jobs carry the substituted schedule; backups stay off).
