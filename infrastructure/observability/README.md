# Observability

The cluster's telemetry: logs, traces and metrics in one ClickHouse, with [SigNoz](https://signoz.io) to look at them.
Everything here is delivered by Flux, every image is pinned by digest and every container has a memory limit.

## What talks to what
Each arrow is one rule in `src/release/policies.yaml`. Both namespaces deny everything else, both ways, and nothing
leaves the cluster.

```
collectors outside --HTTPS /otlp--> Traefik --OTLP 4320/4321 (tokens)--.
                                                                       v
apps in kit.telemetry/client namespaces --OTLP 4317/4318--> SigNoz's collector --> ClickHouse <-- SigNoz (UI, API) <-- Traefik /signoz (TLS)
node agent (observability-agent) ---------OTLP 4319-------^      ^                                ^
cluster collector (events, object state) --OTLP 4319------'      |                                '-- setup Job (SigNoz's API)
                                                       scrapes --'
                                                       (fixed list: Flux, Postgres, CNPG, Garage, Longhorn,
                                                        ClickHouse, Keeper, SigNoz, collectors)
```

The keys Job only writes Secrets (in `observability`, through the Kubernetes API) and talks to no part of the stack.

The node agent reads container logs (`/var/log/pods`, read-only) and the kubelet's metrics, and takes no traffic. The
cluster collector reads the Kubernetes API: events, object state, and once a minute each Kustomization and
HelmRelease's Ready status as the metric `kit.flux.ready`.

## What is kept
SigNoz's collector runs every record through filters generated from a list in the kit
(`kit/telemetry/allowlist.yaml`, written to `src/release/collector-values.yaml`): only the listed keys of the listed
apps, the text of the listed platform containers with secret-shaped strings replaced, the level only for everything
else, and only the listed metric names and labels. A record that doesn't fit is reduced, not stored as it came. The
scrapes are a fixed list too, never "everything with an annotation".

## Data from outside the cluster
A collector on a machine beside the cluster (the `collector` component) can send to `https://<OBS_HOST>/otlp/host` (a
virtual-machine host's activity, logs only) or `/otlp/desktop` (a PC's coding agents and programs). Traefik checks the
sender's address against `OTLP_SENDERS_RANGE` and the request's size (8 MiB). The collector then checks the token, one per
path (Secret `otlp-senders`, keys `host` and `desktop`), and the same list as the sender's own: a name that isn't on it is
dropped whole. Plain HTTP isn't routed. Traefik and the stack's own pods are all that
reach the two ports, and those pods need a token too.

As installed, the range is `127.0.0.1/32`: nothing outside gets in until you set it. To revoke a token, replace its value in the
Secret (an empty value keeps the old one). Without the Secret both ports refuse everything: ConfigMap
`otlp-no-tokens`, which holds no token, stands in for it. A cluster that takes nothing from outside leaves out the
Kustomization `observability-otlp` and the Secret.

## The troubleshooting dashboards
One folder each under `src/templates`: `dashboard.json`, and `manifest.yaml`, which says when the dashboard fits and what
its variables are. The setup Job publishes the dashboards. The telemetry MCP (`apps/telemetry-mcp`) reads the manifests,
picks the one that fits an error and gives a link with the variables and the time filled in.

| Dashboard | For |
|---|---|
| `flux-reconcile-failure` | a Kustomization or HelmRelease that isn't Ready, or a change that didn't arrive |
| `pod-crash-oom` | a pod that restarts, won't start or was killed |
| `slow-or-failing-requests` | a service that answers with errors or too slowly |
| `backup-restore-failure` | a late backup, a failed drill, a volume that fills up |
| `trace-view` | one trace, or anything the others don't cover |
| `agent-sessions` | the coding agents' sessions (below) |

To add one: add its folder, list both files in `src/templates/kustomization.yaml`, and the dashboard in
`src/setup/plan.json`. In a link to another dashboard write `dashboard-id:<name>`: the Job fills in the id, and the one
it names must come first in the plan.

## The "Agent sessions" dashboard
What Claude Code and Codex sessions did, from the records the kit's PCs send. Its variables `repo` (`owner/name`),
`issue` and `role` (the machine) each start as `all`. Type `all` again to clear one; an empty box matches nothing.

- **The issue's sessions:** each session linked to the repo and issue, with cost, tokens, tool calls and errors.
- **Tool calls that never finished:** allowed to run, with no result yet.
- **The most expensive sessions:** the 20 highest in the window, with or without an issue.

Costs are estimates at API prices, to compare sessions with each other. They aren't a bill.

## Folders
| Folder | Flux Kustomization | What |
|---|---|---|
| `src/keys` | `observability-keys` | Makes the stack's passwords and the outside senders' tokens when they're missing, and copies Garage's metrics token (a cluster with a private repo brings them with SOPS instead) |
| `src/release` | `observability` (never pruned) | SigNoz's chart 1.0.2, the generated collector values, the cluster collector, the network policies |
| `src/agent` | `observability-agent` | The node agent |
| `src/route` | `observability-route` | A private certificate authority, Traefik's default certificate for the cluster's LAN address, and `/signoz` |
| `src/otlp` | `observability-otlp` | `/otlp/host` and `/otlp/desktop`: the way in for collectors outside the cluster |
| `src/setup` | `observability-setup` | The setup Job: retention, the Editor account an MCP uses and its key, the Flux dashboard and the troubleshooting ones, the `Claude views` list. A rerun changes nothing and ends `0 changes, 0 drift` |
| `src/templates` | (part of `observability-setup` and of the MCP's) | The troubleshooting dashboards and their manifests |

Variables: `OBS_HOST` (the cluster's LAN address; the certificate and SigNoz's own links use it),
`OTLP_SENDERS_RANGE` (one CIDR range that may send from outside; default 127.0.0.1/32),
`CLICKHOUSE_VOLUME_SIZE` (default 10Gi), `CLUSTER_NAME` (default continuo), `OBS_RETENTION_TRACES_DAYS` and
`OBS_RETENTION_LOGS_DAYS` (default 7), `OBS_RETENTION_METRICS_DAYS` (default 30).

## What differs from SigNoz's chart defaults, and why
| Setting | Why |
|---|---|
| The statistics reporter and analytics off | Nothing reports out |
| The community image | The open-source build |
| ClickHouse's password from a Secret | The chart's default is published |
| `histogram-quantile` from our image (below), not downloaded at start | The download isn't checked |
| The collector opens OTLP only (4317, 4318, 4319 for the agents, and 4320 and 4321 for outside senders, with a token) | The other receivers aren't used |
| A failed install or upgrade is neither retried nor rolled back | A half-done ClickHouse change is easier to read than undo |
| pprof and the version banner off | Not needed, and the banner looks for new versions |
| ClickHouse capped at 2 GiB, its caches cut, system logs kept 3 days, 1 GiB of disk kept free | It fits the budget, and a full disk stops inserts before it stops ClickHouse |
| ClickHouse's `zookeeper_log`, `aggregated_zookeeper_log`, `trace_log` and `processors_profile_log` off, and its query profiler | The collector's many small inserts make them outgrow the telemetry on a 10 GiB volume |
| ClickHouse merges two at a time, in small blocks | One merge of log lines takes up to 300 MiB; with 16 at once live inserts were refused |
| `telemetry_reader` reads 1,024 rows at a time, on at most 4 threads | A week of log lines then fits its 256 MiB |
| Keeper keeps at most 32 MiB of its logs in memory | The defaults allow 1.5 GiB; at its limit it refuses writes and telemetry stops |

## Memory budget (limits)
| Part | Limit |
|---|---|
| ClickHouse | 2048 MiB |
| Keeper | 192 MiB |
| ClickHouse operator and its metrics | 128 MiB |
| SigNoz | 384 MiB |
| SigNoz's collector | 320 MiB |
| Node agent | 160 MiB |
| Cluster collector | 96 MiB |
| Short-lived Jobs (one at a time) | 128 MiB |
| The telemetry MCP (on the PC's side of the budget) | 128 MiB |
| **Total** | **3584 MiB** |

## The capacity test
For a test cluster only: the copies it writes look like real telemetry. Run it after a change to a limit, a chart or what
is collected, with the stack up for at least an hour.

1. `python3 tests/load.py fill` prints SQL that copies the last ten minutes back over the last seven days. Pipe it to
   `clickhouse-client` as `clickhouse-admin`.
2. Send the instrumented app steady requests, and start `tests/measure-memory.sh 15`.
3. While it measures, run `OPTIMIZE TABLE signoz_metrics.samples_v4 FINAL` (and the same for `signoz_logs.logs_v2` and
   `signoz_traces.signoz_index_v3`), then `tests/load.py search --url <ClickHouse's HTTP port, forwarded>` with
   `telemetry_reader`'s password in `TELEMETRY_READER_PASSWORD`. It runs the telemetry MCP's own queries: ten, over
   1 hour and over 7 days.

It passes when nothing restarts, ClickHouse peaks under 90% of its limit, every search ends within 10 seconds
and finds something (errors in flux-system may be none), and
Postgres and Flux stay Ready.

Measured 2026-12-21 on the 12 GiB test cluster, with nearly seven days stored at 2.5 times the log rate it settles at, in MiB:

| Part | Mean | Peak | Limit |
|---|---|---|---|
| ClickHouse | 1264 | 1399 | 2048 |
| Keeper | 85 | 85 | 192 |
| Operator and its metrics | 30 | 30 | 128 |
| SigNoz | 45 | 45 | 384 |
| SigNoz's collector | 141 | 150 | 320 |
| Node agent | 62 | 65 | 160 |
| Cluster collector | 53 | 55 | 96 |

All 20 searches passed, during the forced merge and after it. The slowest, every error of the week, took 9.3 s during the
merge and 7.0 s after. One forced merge of spans met ClickHouse's own ceiling (1536 MiB) and was retried by itself. The
node peaked at 7.3 of 12 GiB. On disk, telemetry takes about 75 MiB a day and ClickHouse's own logs about 0.5 GiB, kept
3 days.

### A production cluster's first hours
For comparison, a 24 GiB cluster with real telemetry only, over its first 11 hours (2026-12-21), sampled every 30 seconds
by the stack itself, in MiB:

| Part | Mean | Peak | Limit |
|---|---|---|---|
| ClickHouse | 1056 | 1259 | 2048 |
| Keeper | 81 | 89 | 192 |
| Operator and its metrics | 29 | 32 | 128 |
| SigNoz | 43 | 54 | 384 |
| SigNoz's collector | 143 | 171 | 320 |
| Node agent | 56 | 60 | 160 |
| Cluster collector | 51 | 55 | 96 |

Nothing restarted by itself. The telemetry took 27 MiB of disk and ClickHouse's own logs 225 MiB. The operator's peak adds
its two containers' own peaks.

## Accounts
- `signoz-admin`: SigNoz's sign-in, made by SigNoz at start from the Secret.
- `clickhouse-admin`: SigNoz and its collector.
- `signoz-editor-key`: made by the setup Job: the key of SigNoz service account `claude-views` (Editor), for an MCP.
- `clickhouse-reader`: `telemetry_reader`, read-only with time, memory, row and concurrency limits, in ClickHouse's own
  users file (only its hash), so nothing can widen it at run time.
- `garage-metrics`: Garage's metrics token, mounted as a file for its scrape.
- `otlp-senders`: the outside senders' two tokens, mounted as files. Each can only write telemetry.

## Tests
- `tests/check-sums.sh`: `src/SHA256SUMS` matches `src/`.
- `tests/vendor.sh`: each chart and image digest is what upstream serves for its version.
- `tests/render.sh`: renders both charts with these values; the kit's tests check the render.
- `tests/validate-collectors.sh`: the node agent's and the cluster collector's rendered configs, checked by their own image.

## images/histogram-quantile
SigNoz's percentile queries call a small program, `histogram-quantile`. Its chart downloads that program from GitHub
every time ClickHouse starts, and doesn't check what it got. This image carries the same file (v0.0.1, linux/amd64),
checked by SHA-256 when the image is built. It runs as an init container and copies the program to
`/out/histogramQuantile`.

`.github/workflows/images.yml` builds it, runs `tests/image.sh` on it and pushes it to
`ghcr.io/jeffbasso/continuo/histogram-quantile`. The program is SigNoz's, under its own licence, which the image has at
`/LICENSE`.

## Known limits
- The ClickHouse operator's own account keeps its published default password. It reaches only this namespace's
  ClickHouse, which the network policies keep in.
- While the cluster is down, so is the telemetry about it.

## Licence
MIT; see the repo's [LICENSE](../../LICENSE).
