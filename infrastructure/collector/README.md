# collector

The OpenTelemetry Collector ([otelcol-contrib](https://github.com/open-telemetry/opentelemetry-collector-releases)
0.167.0) as a service on the machine that hosts the cluster: a Windows PC with Hyper-V, or a Proxmox host. It runs
beside the cluster, not in it, so what happens on the host is kept while the cluster is down.

## What it sends
- **The host stream** (`service.name` `kit-host-activity`): one log record per action on the host. On Hyper-V, the
  commands run through the JEA endpoints `kit.hv.read` and `kit.hv.install`, from their transcripts. On Proxmox, the
  API calls of `mcp-reader@pve` and `mcp-install@pve` and every task, from the access log and the task log.
- **The desktop stream**: what programs on the PC send to the intake on 127.0.0.1 (OTLP, gRPC and HTTP, with a key).

| Attribute | Hyper-V | Proxmox |
|---|---|---|
| `kit.host.kind` (resource) | `hyperv` | `proxmox` |
| `kit.host.door` | the endpoint | `api` or `task` |
| `kit.host.account` | the account | the account, with its token's name |
| `kit.host.run_as` | the virtual account | - |
| `kit.host.action` (also the body) | the cmdlet | `GET /nodes/{}/qemu/{}/config`, or the task's type |
| `kit.host.parameters` | the parameters' names | - |
| `kit.host.result` | - | `ok` or `error` |
| `kit.host.session`, `kit.host.started` | the session, from the file's name | the task's process and start |

A session, a task or an API call is one trace id, made from the file's name or the entry, so reading a file again gives
the same ids.

## Names, never values
The first step of reading keeps only names on `kit/collector/allowlist.yaml`'s lists: a cmdlet, a parameter, a word of
an API path. A value, an output, an error text, a VM's name or a path never reaches the queue, the collector's log or
the cluster. A line in a form it doesn't know is dropped. The desktop stream is cut to each sender's own list.

The coding agents, Claude Code (`claude-code`) and Codex (`codex_exec`), and the record that ties a session to its issue
(`kit-agent-telemetry`) have their list in `kit/telemetry/allowlist.yaml`, which the cluster's filter is made from too.
Kept: event names, counts, durations, costs, tool and model names, and session ids. Dropped: prompts, replies, commands, paths,
arguments, output, error text, accounts and the PC's name. Each of their records carries `kit.machine.role`, which the
collector sets from `KIT_OTEL_MACHINE_ROLE`, over anything a client sent.

One thing to know: to recognize a file after it's renamed, the collector's positions file keeps the first bytes of
each file it reads. For a transcript that is part of the header (500 bytes: the PC's and the account's name). For the
Proxmox access log it is the first 72 bytes of the first line, and for the task index the first 64. Those are an address,
an account, a time and the start of a request. It stays on the host, in a folder only the service and administrators
can read.

## Nothing is lost
Each stream has its own queue on disk, about 300 MB, which survives a restart and waits for a cluster that is off for
as long as it takes. When the host stream's queue is full, reading stops and goes on from the same place later. When
the desktop stream's is full, the newest records are dropped. A cluster that answers no (a revoked token, no route)
would make the collector drop a record, so a refused host record goes to `refused/host.json` instead, and is sent
again after the next install or update. That file is held to 200 MB.

## What's here
- `src/config/`: the config files, all generated (`uv run kit docs`). `host-hyperv.yaml` and `host-proxmox.yaml` hold
  a receiver and nothing else; everything after it is the same file on both hosts.
- `src/pins.json`: the program's version, address and hash for Windows and Linux, the Windows service wrapper's, and the feature gate it starts with.
- `tests/check-sums.sh` checks `src/SHA256SUMS`.

| Setting (environment) | What it is |
|---|---|
| `KIT_OTEL_DATA`, `KIT_OTEL_KEYS` | the folders for positions and queues, and for tokens and authorities |
| `KIT_OTEL_HOST_KIND`, `KIT_OTEL_HOST_FILES` | `hyperv` or `proxmox`, and where the activity files are |
| `KIT_OTEL_HOST_ENDPOINT`, `KIT_OTEL_DESKTOP_ENDPOINT` | where each stream goes, `https://<address>/otlp/host` and `https://<address>/otlp/desktop` |
| `KIT_OTEL_GRPC_PORT`, `KIT_OTEL_HTTP_PORT` | the intake's ports on 127.0.0.1 |
| `KIT_OTEL_METRICS_PORT` | the collector's own numbers, on 127.0.0.1 |
| `KIT_OTEL_MACHINE_ROLE` | which machine the coding agents ran on (`desk` when it isn't set); never its name |

The program needs `--feature-gates=stanza.synchronousLogEmitter`: a position is then saved only once its record is in
the queue.
