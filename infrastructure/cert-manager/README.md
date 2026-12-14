# cert-manager

[cert-manager](https://cert-manager.io) v1.21.3, installed for one user: the Barman Cloud plugin that backs up
CloudNativePG's Postgres clusters. The plugin brings its own self-signed `Issuer` and `Certificate`s for the mTLS
between the operator, the plugin and each Postgres instance's sidecar. Nothing else uses it: there's no
`ClusterIssuer`, no ACME, and Postgres's own TLS stays on CloudNativePG's certificates. Widening its use is a later
decision.

## What's here
- `src/release/`: the `cert-manager` namespace (Pod Security `restricted`), the jetstack HelmRepository and the
  HelmRelease: chart v1.21.3, CRDs with the chart (kept if the release goes), one replica each of the controller,
  webhook and cainjector, every image by digest, memory requests and limits, the startup check off, and metrics on
  9402 annotated `prometheus.io/*` for a scraper (no ServiceMonitor or PodMonitor).
- `tests/chainsaw/`: `installed` (the release Ready, three Deployments Available) and `issue` (a self-signed
  Certificate becomes Ready). `tests/vendor.sh` checks the chart digest and every image digest against upstream;
  `tests/check-sums.sh` checks `src/SHA256SUMS`.

## Memory
| Part | Request | Limit |
|---|---|---|
| controller | 48 Mi | 128 Mi |
| webhook | 24 Mi | 64 Mi |
| cainjector | 48 Mi | 128 Mi |

## Upgrading
A new chart version: its version in `helmrelease.yaml` and `tests/vendor.sh`, its digest in `vendor.sh`, every image
digest, and the pins in pcb-design-kit's `deploy/images/pins.env`, in one change.
