# Changelog: observability

## Unreleased
- First release: SigNoz's chart 1.0.2 (SigNoz v0.154.0) with ClickHouse 25.12.5, every image by digest and every
  container with a memory limit (3 GiB in all); the collector's filters generated from the kit's telemetry allowlist;
  the node agent and the cluster collector (k8s-infra 0.18.0); a fixed list of scrapes; `kit.flux.ready` for each
  Kustomization and HelmRelease; Cilium policies, deny by default both ways, no egress; `/signoz` over TLS with a
  private authority; the keys Job for a cluster with no private repo.
- The way in for collectors outside the cluster: `/otlp/host` and `/otlp/desktop` over TLS, each with its own token, for one
  address range (`OTLP_SENDERS_RANGE`; closed by default), with a size limit and the allowlist again.
- Fixed: without the Secret `otlp-senders`, SigNoz's collector never became ready and was restarted again and again.
- The "Agent sessions" dashboard: Claude Code's and Codex's sessions by repo, issue and machine, the tool calls that
  never finished, and the most expensive sessions.
- Five troubleshooting dashboards, each with a manifest that says when it fits: Flux reconcile failures, pod crashes, slow
  or failing requests, backup and restore failures, and one trace. "Agent sessions" is in the same folder now.
- What the store keeps, for those: a platform line's own level, an event's namespace, a container's last exit reason, what
  a Flux object depends on, and Longhorn's volume state by name.
- The private authority is limited to the cluster's LAN address and to servers, so trusting it on a PC trusts nothing
  else. It keeps its key, so the certificate in use stays valid. A PC that trusted the earlier one: remove that first.
  A changed `OBS_HOST` reissues it, so trust it again. `/signoz` without the slash opens SigNoz.
- ClickHouse's four biggest system logs and its query profiler off: they outgrew the telemetry on the volume.
- ClickHouse at 2 GiB, merging two at a time in small blocks; Keeper's log caches cut to fit its limit; small read
  blocks for `telemetry_reader`.
- The capacity test: `tests/load.py` and `tests/measure-memory.sh`.
- The `histogram-quantile` image: SigNoz's v0.0.1 program, checked by hash, for ClickHouse's init container.
