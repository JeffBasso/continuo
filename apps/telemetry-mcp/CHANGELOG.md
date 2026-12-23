# Changelog: telemetry-mcp

## Unreleased
- The service and its image: MCP over HTTP behind a token, reading the telemetry store as `telemetry_reader`.
- A link gives an optional variable's value as a list. SigNoz shows such a variable as a multi-select, and put a plain
  value back to all.
- In the cluster: `src/` runs it in `observability` behind `/telemetry` on Traefik. Only Traefik can reach it, and it can
  reach ClickHouse, SigNoz, the collector and DNS, nothing else. The token is made by the `observability-keys` Job.
- `create_view` says which issues it takes: only those of the repo that holds the templates.
