# cloudnative-pg

The [CloudNativePG](https://cloudnative-pg.io) operator 1.31.0 and its
[Barman Cloud plugin](https://github.com/cloudnative-pg/plugin-barman-cloud) v0.16.0. The operator runs Postgres
clusters (the `postgres` component makes one); the plugin backs them up to an S3 store, WAL continuously and base
backups on a schedule, through a sidecar it puts in each instance pod. 1.31 is the last CloudNativePG minor with the
built-in Barman backups; using the plugin from the start lets the operator follow upstream past 1.32.

## What's here
- `src/release/`: the `cnpg-system` namespace (Pod Security `restricted`), the CloudNativePG HelmRepository and the
  operator's HelmRelease (chart 0.30.0, CRDs with the chart, one replica, 128 Mi request and 256 Mi limit, the image by
  digest, metrics on 8080 annotated `prometheus.io/*`, no PodMonitor).
- `src/plugin/`: the plugin's HelmRelease (chart 0.9.0 from the same repository, after the operator; both images by
  digest; 32 Mi request and 128 Mi limit). Its chart makes a self-signed `Issuer` and the `barman-cloud-client` and
  `barman-cloud-server` Certificates, so it needs cert-manager (the `cert-manager` component).
- `tests/chainsaw/installed`: both releases Ready, both Deployments Available, both Certificates Ready.
  `tests/vendor.sh` checks both chart digests and every image digest against upstream; `tests/check-sums.sh` checks
  `src/SHA256SUMS`.

## Upgrading
Bump the operator and the plugin together, to the versions upstream pairs: each chart version in its `helmrelease.yaml`
and `tests/vendor.sh`, the chart digests, the image digests, and the pins in pcb-design-kit's `deploy/images/pins.env`.
Chainsaw on a throwaway cluster runs before test, and prod takes it only by promotion.
