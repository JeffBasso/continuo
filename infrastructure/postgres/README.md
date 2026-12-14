# postgres

The platform's Postgres: one [CloudNativePG](https://cloudnative-pg.io) cluster running Postgres 18, on Longhorn,
backed up to Garage by the Barman Cloud plugin (WAL continuously, a base backup nightly), with a nightly canary row
and a weekly restore drill that proves the backups restore. Needs the `cloudnative-pg`, `cert-manager`, `longhorn` and
`garage` components, and the `postgres` and `postgres-drill` namespaces (the standalone entry has them).

## What's here
- `src/keys/`: only for a cluster with no private repo. A Job (`postgres_keys.py --apply`) makes the Secrets below
  when they are missing and never changes one that exists. `--print` gives fresh values for a private repo's SOPS
  files (pipe it to `sops --encrypt`, never to disk).
- `src/cluster/`: the Cluster `postgres` (Postgres 18 by digest, `PG_INSTANCES` instances, superuser login off, one
  database `continuo` owned by `app`, the managed role `drill`, `shared_buffers` 128 MB for the `PG_MEMORY_LIMIT`
  1 Gi limit, a `PG_STORAGE_SIZE` Longhorn volume in Longhorn's hourly snapshots but not its daily backup); the
  ObjectStore `postgres-garage` (`s3://postgres/` with `postgres-writer`'s key, base backups uncompressed so the
  stick's restic copy deduplicates them, WAL compressed with zstd, kept `PG_RETENTION`); the ScheduledBackup
  `postgres-nightly` (`PG_BACKUP_SCHEDULE`, UTC, 07:00 by default, and one at once); and a NetworkPolicy.
- `src/canary/`: the schema Job (as `app`: schema `kit_drill`, table `canary`, `drill` may insert and read it) and the
  canary CronJob (`PG_CANARY_SCHEDULE` in `KIT_TZ`, 00:30 by default: one row as `drill`).
- `src/drill/`: the weekly restore drill (`drill.py`, CronJob `postgres-drill`, `PG_DRILL_SCHEDULE` in `KIT_TZ`,
  Sunday 09:00 by default). See "The drill".
- `tests/chainsaw/`: `installed` (healthy, archiving, first backup completed, TLS required, superuser off, the canary
  works) and `drill` (two canaries, then the real drill without the stick step). `tests/vendor.sh` checks the image
  digests against upstream; `tests/check-sums.sh` checks `src/SHA256SUMS`.

## Connecting
`postgres-rw.postgres.svc:5432`, TLS required: a connection without it is refused by the first `pg_hba` rule. Verify
the server with `sslmode=verify-full` against `ca.crt` in Secret `postgres/postgres-ca`. Only pods in namespaces
labelled `kit.postgres/client=true` reach port 5432. Nothing reaches it from outside the cluster.

## Secrets
| Secret | Keys |
|---|---|
| `postgres/postgres-app` | `username` (`app`), `password`: the `continuo` database's owner (basic-auth) |
| `postgres/postgres-drill` | `username` (`drill`), `password`: the canary's role (basic-auth) |
| `postgres-drill/postgres-drill` | the same as `postgres/postgres-drill`: a restored copy keeps drill's password |
| `postgres/postgres-s3` | made by Garage's keys Job or SOPS: `postgres-writer`'s key and `REGION` |
| `postgres-drill/postgres-drill-s3` | made by Garage's keys Job or SOPS: `postgres-drill-reader`'s and `postgres-drill-status`'s keys and `REGION` |

## The drill
Each Sunday the drill rebuilds the database from its backups in throwaway clusters in `postgres-drill`, one at a time,
and deletes each one when it's done:
1. **stick**: when the Proxmox host's 05:00 drill has restored the USB stick's newest copy into `drill-restore`
   (`backup-status/drill.json` fresh and good), it restores from there; the newest canary must be at most 25 hours
   older than the stick snapshot.
2. **garage**: it restores the live archive to its newest point; the newest canary must be at most 25 hours old.
3. **pitr**: it restores to a moment between the two newest canaries; the older must be there and the newer not.

The throwaways recover with the plugin and archive nothing. SQL runs in a short-lived pod as `drill` over TLS with
`verify-full`. The result goes to `backup-status/postgres-drill.json` (with `postgres-drill-status`'s key), and
Garage's `backup-alerts` job keeps an issue open while the last drill failed or none has passed in 8 days. In a
new cluster's first 15 days the stick and point-in-time steps are skipped when they lack the history they need.
`PG_DRILL_SUSPEND` `true` stops it (the standalone entry: no stick, no alerts); `PG_DRILL_STICK` `false` drops the
stick step. Its log: `kubectl -n postgres-drill get jobs`, then `kubectl -n postgres-drill logs job/<the newest>`.

## Values (postBuild.substitute)
| Value | Default | What |
|---|---|---|
| `PG_INSTANCES` | `1` | instances (one node: one) |
| `PG_STORAGE_SIZE` | `10Gi` | the volume, and each drill throwaway's |
| `PG_MEMORY_REQUEST`, `PG_MEMORY_LIMIT` | `512Mi`, `1Gi` | the instance's memory, and each throwaway's |
| `PG_RETENTION` | `14d` | how long backups are kept |
| `PG_BACKUP_SCHEDULE` | `0 0 7 * * *` | the nightly base backup (six fields, UTC) |
| `PG_METRICS_NAMESPACE` | `observability` | the namespace allowed to scrape port 9187 |
| `PG_CANARY_SCHEDULE` | `30 0 * * *` | the canary row, in `KIT_TZ` |
| `PG_DRILL_SCHEDULE` | `0 9 * * 0` | the drill, in `KIT_TZ` |
| `PG_DRILL_SUSPEND` | `false` | `true` stops the drill |
| `PG_DRILL_STICK` | `true` | `false` drops the stick step |
| `KIT_TZ` | `America/Chicago` | the CronJobs' time zone |

## Upgrading
A Postgres 18 minor: the digest in `src/cluster/cluster.yaml`, `src/canary/*.yaml`, `src/drill/cronjob.yaml` and
pcb-design-kit's `deploy/images/pins.env` together; CloudNativePG rolls the instance. A major upgrade is its own
change. Chainsaw on a throwaway cluster runs before test, and prod takes it only by promotion.
