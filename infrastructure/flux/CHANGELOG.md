# Changelog: flux

Releases are tagged `flux-v<n>`.

## Unreleased
- `standalone/`: Kustomization `cilium` (the cluster's network, never pruned); `hello` depends on it.
- First release: Flux v2.10.1's `install.yaml`, and `standalone/`, the entry a cluster with no private repo watches.
- Cluster test `tests/chainsaw/ready`: the source and every Kustomization in `standalone/` are Ready at the tested revision.
