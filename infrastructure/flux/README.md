# Flux

[Flux](https://fluxcd.io) keeps the cluster the way Git says it should be. The [bootstrap](../bootstrap/) installs it
as its last step and points it at Git; from then on every change to the cluster, a Flux upgrade included, is a
commit. The cluster never writes to Git.

## What's here
- `src/`: Flux's own install, `install.yaml` from the pinned Flux release, byte for byte, with a
  `kustomization.yaml`. Flux reconciles itself from here, so upgrading Flux is a change to `install.yaml` and its
  line in `src/SHA256SUMS`. `tests/check-sums.sh` checks the two agree.
- `standalone/`: what a cluster watches when it has no private repo. It holds the `hello` namespace and eight Flux
  objects: the GitRepository `continuo` (this repo's `main`), the Kustomization `cluster` (this folder), `flux`
  (`src/`, never pruned), `cilium` ([the network](../cilium/), never pruned), `hello`
  ([apps/hello](../../apps/hello/), with its default values, after `cilium`), and [Longhorn](../longhorn/) in three
  stages: `longhorn-crds` and `longhorn` (never pruned), then `longhorn-jobs`, with its default values.

## With a private repo
Give the bootstrap `-Temperament <owner>/<name>` and it watches that repo's `clusters/test` folder instead (or
`clusters/prod` with `-Environment prod`), over SSH with a read-only deploy key, and decrypts its SOPS-encrypted
secrets with that environment's age key. The keys come from 1Password, read by a service account. Such a folder
holds the same objects as `standalone/`, with the GitRepository `continuo` pinned to a branch (test) or an exact
commit (prod), its own values for the apps, and its own encrypted secrets.

## Moving a cluster
A rerun of the bootstrap never moves a cluster to another repo or folder: it stops and says what the cluster watches
now. To move one on purpose, suspend its entry first, because deleting a Kustomization with `prune: true` deletes
everything it applied unless it is suspended:

```
kubectl -n flux-system patch kustomization cluster --type merge -p '{"spec":{"suspend":true}}'
kubectl -n flux-system delete kustomization cluster
```

Then run the paste with the new `-Temperament` or `-Environment`. What was running keeps running while the new
source takes over; delete the old GitRepository once it has.

## A fix by hand
Flux puts back anything that differs from Git. A fix made with `kubectl` must also go into Git, or that resource's
Kustomization is suspended first (`flux suspend kustomization <name>`, then `flux resume kustomization <name>` once
Git has the fix). Otherwise Flux reverts it at its next reconcile.

## Releases
Tagged `flux-v<n>` when `src/` changes. What changed: [CHANGELOG.md](CHANGELOG.md).

## Licence
MIT; see the repo's [LICENSE](../../LICENSE). Flux's `install.yaml` is Flux's own, under the Apache License 2.0.
