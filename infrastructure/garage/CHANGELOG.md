# Changelog: garage

Releases are tagged `garage-v<n>`.

## Unreleased
- Telemetry: Garage sends its traces to the telemetry stack's collector (`trace_sink`), and `backup-alerts` pushes its
  gauges there (`OTEL_EXPORTER_OTLP_ENDPOINT`); the `garage` namespace is a telemetry client. The stack scrapes
  `garage-metrics` with the metrics token, which its keys Job copies from `garage-secrets`.
- Postgres: keys `postgres-drill-reader` (read `postgres`, `drill-restore`) and `postgres-drill-status` (read,
  write `backup-status`); the garage-keys Job also makes `postgres/postgres-s3` and `postgres-drill/postgres-drill-s3`;
  `backup-alerts` reports the drill's `postgres-drill.json` (two incidents and two gauges).
- First release: Garage v2.6.0 from its own chart (pinned by commit), image by digest, one pod with
  `replication_factor = 1` on Longhorn, its volumes in no Longhorn recurring job; `garage-s3` on a fixed clusterIP;
  `garage-admin` and `garage-metrics`.
- The setup Job: the layout, the buckets `postgres`, `longhorn`, `chainsaw`, `backup-status` and `drill-restore`, eight
  keys with their grants, and the quotas; idempotent, never deletes, prints drift.
- For a cluster with no private repo, the garage-keys Job makes the Secrets when they are missing.
- Longhorn's backup target is `s3://longhorn@garage/`.
- Cluster tests `installed`, `buckets` and `longhorn-backup`.
- The USB stick's alert CronJob `backup-alerts` (`src/alerts`, Flux `garage-alerts`): one issue per ongoing
  incident from `backup-status`, closed on the next good result; gauges over OTLP or to its log; cluster test `alerts`.
- The alert job watches the host the `backup-alerts` Secret's optional `host` names (`proxmox`, the default, or
  `hyperv`): it reads `backup-status/<host>.json`, and a Hyper-V cluster's issues carry their host in the marker and
  the title, so they never touch the Proxmox cluster's.
