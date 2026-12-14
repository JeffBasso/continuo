# Changelog: postgres

Releases are tagged `postgres-v<n>`.

## Unreleased
- First release: one CloudNativePG cluster, Postgres 18.7 by digest, on Longhorn, TLS required, superuser login off;
  WAL archived and nightly base backups to Garage's `postgres` bucket through the Barman Cloud plugin, kept 14 days;
  the nightly canary row; the weekly restore drill (stick, live archive, point in time) writing
  `backup-status/postgres-drill.json`. Cluster tests `installed` and `drill`.
