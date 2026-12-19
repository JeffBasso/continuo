# Observability

The cluster's telemetry: logs, traces and metrics in one ClickHouse, with [SigNoz](https://signoz.io) to look at them.
Everything here is delivered by Flux, every image is pinned by digest and every container has a memory limit.

## What talks to what
Each arrow is one rule in `src/release/policies.yaml`. Both namespaces deny everything else, both ways, and nothing
leaves the cluster.

```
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

## Folders
| Folder | Flux Kustomization | What |
|---|---|---|
| `src/keys` | `observability-keys` | Makes the stack's passwords when they're missing, and copies Garage's metrics token (a cluster with a private repo brings them with SOPS instead) |
| `src/release` | `observability` (never pruned) | SigNoz's chart 1.0.2, the generated collector values, the cluster collector, the network policies |
| `src/agent` | `observability-agent` | The node agent |
| `src/route` | `observability-route` | A private certificate authority, Traefik's default certificate for the cluster's LAN address, and `/signoz` |
| `src/setup` | `observability-setup` | The setup Job: retention, the Editor account an MCP uses and its key, the Flux dashboard, the `Claude views` list. A rerun changes nothing and ends `0 changes, 0 drift` |

Variables: `OBS_HOST` (the cluster's LAN address; the certificate and SigNoz's own links use it),
`CLICKHOUSE_VOLUME_SIZE` (default 10Gi), `CLUSTER_NAME` (default continuo), `OBS_RETENTION_TRACES_DAYS` and
`OBS_RETENTION_LOGS_DAYS` (default 7), `OBS_RETENTION_METRICS_DAYS` (default 30).

## What differs from SigNoz's chart defaults, and why
| Setting | Why |
|---|---|
| The statistics reporter and analytics off | Nothing reports out |
| The community image | The open-source build |
| ClickHouse's password from a Secret | The chart's default is published |
| `histogram-quantile` from our image (below), not downloaded at start | The download isn't checked |
| The collector opens OTLP only (4317, 4318, and 4319 for the agents) | The other receivers aren't used |
| A failed install or upgrade is neither retried nor rolled back | A half-done ClickHouse change is easier to read than undo |
| pprof and the version banner off | Not needed, and the banner looks for new versions |
| ClickHouse capped at 1.5 GiB, its caches cut, system logs kept 3 days, 1 GiB of disk kept free | It fits the budget, and a full disk stops inserts before it stops ClickHouse |

## Memory budget (limits)
| Part | Limit |
|---|---|
| ClickHouse | 1536 MiB |
| Keeper | 192 MiB |
| ClickHouse operator and its metrics | 128 MiB |
| SigNoz | 384 MiB |
| SigNoz's collector | 320 MiB |
| Node agent | 160 MiB |
| Cluster collector | 96 MiB |
| Short-lived Jobs (one at a time) | 128 MiB |
| The telemetry MCP (on the PC's side of the budget) | 128 MiB |
| **Total** | **3072 MiB** |

## Accounts
- `signoz-admin`: SigNoz's sign-in, made by SigNoz at start from the Secret.
- `clickhouse-admin`: SigNoz and its collector.
- `signoz-editor-key`: made by the setup Job: the key of SigNoz service account `claude-views` (Editor), for an MCP.
- `clickhouse-reader`: `telemetry_reader`, read-only with time, memory, row and concurrency limits, in ClickHouse's own
  users file (only its hash), so nothing can widen it at run time.
- `garage-metrics`: Garage's metrics token, mounted as a file for its scrape.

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
