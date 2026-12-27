# Changelog: telemetry-mcp

## Unreleased
- The service and its image: MCP over HTTP behind a token, reading the telemetry store as `telemetry_reader`.
- A link gives an optional variable's value as a list. SigNoz shows such a variable as a multi-select, and put a plain
  value back to all.
- In the cluster: `src/` runs it in `observability` behind `/telemetry` on Traefik. Only Traefik can reach it, and it can
  reach ClickHouse, SigNoz, the collector and DNS, nothing else. The token is made by the `observability-keys` Job.
- `telemetry_status` looks for the newest metric in the last hour, then a day at a time. It read a week of samples at once,
  which ran out of time on a cluster with a few days of data.
- `list_views` gives the whole date a one-off was made.
- `create_view` says which issues it takes: only those of the repo that holds the templates.
