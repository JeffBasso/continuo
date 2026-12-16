# garage

The cluster's S3 backup shelf: [Garage](https://garagehq.deuxfleurs.fr) v2.6.0, one pod on a Longhorn volume, with the
buckets and keys backups need, Longhorn's backups pointed at it, and metrics for a scraper.

## What's here
- `src/release/`: the chart's GitRepository (Garage publishes no Helm repository; pinned by the commit tag v2.6.0
  points to), the HelmRelease (image by digest; one StatefulSet pod, `replication_factor = 1`; a 1 Gi metadata and a
  `GARAGE_VOLUME_SIZE` data volume on `longhorn`, both in no Longhorn recurring job: Garage is the backup store, so it
  isn't snapshotted or backed up itself), and `garage-s3`, the S3 API (port 3900) on a fixed clusterIP. The chart also
  makes `garage-admin` (the admin API, 3903) and `garage-metrics` (`/metrics` on 3903, `prometheus.io/*` annotations;
  the bearer token is `metricsToken`).
- `src/setup/`: the setup Job. `garage_setup.py` brings Garage to `plan.json` through the admin API: the layout, the
  buckets, every key imported with its grants, and the quotas. It never deletes or narrows anything; drift is printed.
- `src/keys/`: only for a cluster with no private repo. A Job (`garage_keys.py --apply`) makes the five Secrets below
  when they are missing and never changes one that exists. The `postgres` and `postgres-drill` namespaces must exist.
- `src/longhorn/`: Longhorn's default BackupTarget, `s3://longhorn@garage/` with Secret `longhorn-garage`.
- `src/alerts/`: the USB stick's alert CronJob (`backup_alerts.py`, daily at `GARAGE_ALERTS_SCHEDULE`). A host that
  copies `postgres` and `longhorn` to a USB stick writes `backup-status/<host>.json` (`proxmox.json` or
  `hyperv.json`) and `drill.json`; the job reads them with `backup-status-reader`, keeps one issue open per ongoing
  incident (`stick: copy failed`, `no copy`, `nearly full`, `drill failed`, `no drill`, `can't read status`, `missing`,
  `alert token expiring`; on Hyper-V `stick (Hyper-V PC): ...`) and closes it on the next good result. Before the
  first drill, `no drill` waits until the stick's oldest copy is 8 days old. It also reads
  `postgres-drill.json`, which Postgres's weekly restore drill writes, and keeps `postgres: restore drill failed` and
  `postgres: no passing drill in 8 days` the same way (`postgres (Hyper-V PC): ...` on Hyper-V; nothing without that
  object). It files nothing without the optional Secret `backup-alerts` (key `token`; key `label`, if there, labels
  the issues; key `host`, `proxmox` when missing, says which host it watches). Each host's issues carry its own
  marker, so two clusters filing into one repository never touch each other's. Its gauges, with a `host` attribute,
  go to
  `OTEL_EXPORTER_OTLP_ENDPOINT` when set, else to its log.
- `tests/chainsaw/`: `installed`, `buckets`, `longhorn-backup`, `alerts` (against a fake GitHub; the real status
  objects are put back). `tests/vendor.sh` checks the pins against upstream;
  `tests/check-sums.sh` checks `src/SHA256SUMS`.

## Buckets and keys
| Key | Grants |
|---|---|
| `postgres-writer` | read, write `postgres` |
| `longhorn-writer` | read, write `longhorn` |
| `chainsaw` | read, write `chainsaw` |
| `backup-reader` | read `postgres`, `longhorn` |
| `backup-status-writer` | read, write `backup-status` |
| `drill-writer` | read, write `drill-restore` |
| `backup-status-reader` | read `backup-status` |
| `drill-reader` | read `drill-restore` |
| `postgres-drill-reader` | read `postgres`, `drill-restore` (Postgres's restore drill) |
| `postgres-drill-status` | read, write `backup-status` (the drill's `postgres-drill.json`) |

## Secrets
| Secret | Keys |
|---|---|
| `garage/garage-secrets` | `rpcSecret` (64 hex), `adminToken`, `metricsToken` |
| `garage/garage-keys` | `<key>-id` (`GK` + 24 hex) and `<key>-secret` (64 hex), for each key above |
| `garage/backup-alerts` | optional: `token`, the alert job's GitHub token (Issues read and write on one repo), `label`, the issues' label, and `host`, `proxmox` (the default) or `hyperv` |
| `longhorn-system/longhorn-garage` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` (`longhorn-writer`'s), `AWS_ENDPOINTS` (`http://garage-s3.garage.svc.cluster.local:3900`) |
| `postgres/postgres-s3` | `ACCESS_KEY_ID`, `ACCESS_SECRET_KEY` (`postgres-writer`'s), `REGION` (`garage`) |
| `postgres-drill/postgres-drill-s3` | `REGION` (`garage`), `READER_ACCESS_KEY_ID`, `READER_ACCESS_SECRET_KEY` (`postgres-drill-reader`'s), `STATUS_ACCESS_KEY_ID`, `STATUS_ACCESS_SECRET_KEY` (`postgres-drill-status`'s) |

The last three always carry the keys `garage-keys` holds. A `garage-keys` made before a key was added makes the Job skip
the Secret that needs it, with a line saying so.

A private repo brings them SOPS-encrypted: `python3 src/keys/garage_keys.py --print | sops --encrypt ...` makes fresh
values without writing them to disk.

## Flux
`infrastructure/flux/standalone` applies five Kustomizations: `garage-keys` (`src/keys`, after `longhorn`), `garage`
(`src/release`, never pruned, after `longhorn-jobs` and `garage-keys`), `garage-setup` (`src/setup`, `force: true`, after
`garage`) `garage-longhorn` (`src/longhorn`, after `garage-setup`) and `garage-alerts` (`src/alerts`, after `garage-setup`). The `garage` namespace (Pod Security
`restricted`) is the environment's. A private repo's `clusters/<env>` holds the same, without `garage-keys`.

## Values
| Value | Kustomization | Default | Standalone | What it is |
|---|---|---|---|---|
| `GARAGE_VOLUME_SIZE` | `garage` | `80Gi` | `20Gi` | the data volume |
| `GARAGE_S3_CLUSTER_IP` | `garage` | `10.43.0.39` | the same | `garage-s3`'s fixed address |
| `GARAGE_MEMORY_REQUEST` / `_LIMIT` | `garage` | `128Mi` / `512Mi` | the same | Garage's memory |
| `GARAGE_CAPACITY` | `garage-setup` | `80GiB` | `20GiB` | the layout's capacity |
| `GARAGE_QUOTA_POSTGRES` | `garage-setup` | `20GiB` | `5GiB` | |
| `GARAGE_QUOTA_LONGHORN` | `garage-setup` | `15GiB` | `4GiB` | |
| `GARAGE_QUOTA_DRILL_RESTORE` | `garage-setup` | `36GiB` | `9GiB` | |
| `GARAGE_QUOTA_CHAINSAW`, `_BACKUP_STATUS` | `garage-setup` | `512MiB` | the same | |
| `GARAGE_ALERTS_SCHEDULE` | `garage-alerts` | `0 7 * * *` | the same | when the alert job reads the statuses |

## The setup Job
It reruns when its script, plan or values change, and an hour after it last finished. To rerun it now:
`kubectl -n garage delete job garage-setup` (Flux recreates it). Its last line is `garage-setup: <n> changes, <m> drift`.

## Upgrading
A pull request that changes the commit in `src/release/gitrepository.yaml`, the image digest in the HelmRelease, the
pins in `tests/vendor.sh` and `src/SHA256SUMS`, together.
