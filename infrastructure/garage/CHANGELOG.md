# Changelog: garage

Releases are tagged `garage-v<n>`.

## Unreleased
- First release: Garage v2.6.0 from its own chart (pinned by commit), image by digest, one pod with
  `replication_factor = 1` on Longhorn, its volumes in no Longhorn recurring job; `garage-s3` on a fixed clusterIP;
  `garage-admin` and `garage-metrics`.
- The setup Job: the layout, the buckets `postgres`, `longhorn`, `chainsaw`, `backup-status` and `drill-restore`, eight
  keys with their grants, and the quotas; idempotent, never deletes, prints drift.
- For a cluster with no private repo, the garage-keys Job makes the Secrets when they are missing.
- Longhorn's backup target is `s3://longhorn@garage/`.
- Cluster tests `installed`, `buckets` and `longhorn-backup`.
