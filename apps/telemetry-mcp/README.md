# Telemetry MCP

An MCP server that answers short questions about this cluster's logs, traces and metrics, and gives a filled-in link to
the SigNoz dashboard that fits an error. It's for an AI assistant: every reply is small (2 KB, 8 KB at most), and none is
a page of raw log.

| Tool | Answers |
|---|---|
| `telemetry_status` | when each signal and service was last seen, disk used, what was dropped |
| `top_errors` | the errors in a window, grouped, each with a sample, trace IDs and the template that fits |
| `search` | counts by group, and at most 5 short samples |
| `trace_summary` | one trace: its slowest and failing spans, and its log lines by level |
| `metric_summary` | one metric: least, average, 95th percentile, most, last, and where it's heading |
| `list_names` | services, metrics, namespaces and fields to filter by |
| `list_templates`, `view_link` | the dashboards that fit an error, and the link to one |
| `create_view`, `list_views`, `keep_view`, `delete_view` | a one-off dashboard, when no template fits |

## How it's kept safe
- Every request needs the bearer token; without it the answer is 401.
- It reads ClickHouse as `telemetry_reader`, whose limits are set on the server: read only, 10 seconds, 256 MiB, 1,000
  rows. Every query is written in the code with bound parameters; no tool takes SQL.
- Only the cluster's proxy can reach it; its neighbours can't.
- It changes only dashboards tagged `claude-view`, never one that Git manages.
- Text that came from telemetry is marked as untrusted data.
- Its own log lines name the tool that was called, never what it was asked.

## Settings
| Variable | Default | What it is |
|---|---|---|
| `CLICKHOUSE_URL`, `SIGNOZ_URL` | | where the two are, inside the cluster |
| `PUBLIC_URL` | | SigNoz's address in a browser, for the links |
| `TEMPLATES_DIR` | | the folder of template manifests |
| `SECRETS_DIR` | | files `token`, `clickhouse-password` and `signoz-key` |
| `VIEW_DAYS_AFTER_ISSUE`, `VIEW_DAYS` | `7`, `14` | how old a one-off must be before it can be deleted |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | | the telemetry collector; without it, it sends nothing |

## In the cluster
`src/` holds the Deployment, its Service, the route `/telemetry` (TLS only), its network policy, and the manifests of the
dashboards that observability publishes. Flux applies it after observability, its setup Job and its route.

| Flux value | Default | What it is |
|---|---|---|
| `OBS_HOST` | `127.0.0.1` | the cluster's LAN address, for the links |
| `TELEMETRY_VIEW_DAYS_AFTER_ISSUE`, `TELEMETRY_VIEW_DAYS` | `7`, `14` | as the last two settings above |

Its Secrets, all in `observability`: `telemetry-mcp` (`token`, what a caller sends), `clickhouse-reader`, and
`signoz-editor-key`, which the setup Job makes. A changed one is used at once, with no restart.

`tests/chainsaw/` proves it in a real cluster: who can reach it (`auth`), that a failed request is found (`errors`), what
its database account can't do (`limits`), and that every dashboard's panels run and one-offs follow the rules (`views`).
`tests/image.sh` runs the image against ClickHouse with SigNoz's own tables, at the versions
[observability](../../infrastructure/observability/) pins.

## Licence
MIT; see the repo's [LICENSE](../../LICENSE).
