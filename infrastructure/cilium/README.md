# cilium

The cluster's network: [Cilium](https://cilium.io) 1.20.5, in place of K3s's flannel, its network policy and
kube-proxy. The paste installs it inside the VM before the node can be Ready, and Flux owns it from then on.

## What's here
- `src/install.yaml`: Cilium's Helm chart rendered once with `values.yaml`, images pinned by digest. `src/SHA256SUMS`
  lists it, and the paste's pin is the same hash.
- `values.yaml`: kube-proxy replacement with the API at `127.0.0.1:6443` (every cluster is one node), IPAM from
  Kubernetes (K3s's pod range), one operator, and Hubble relay, metrics and UI with no ingress. Hubble's certificates
  are made in the cluster by a job, so the render holds no private key.
- `tests/render.sh <out>`: renders it again (pinned helm and chart, sha256-checked); CI checks it gives the same bytes.

## K3s
The node runs K3s with `flannel-backend: "none"`, `disable-network-policy: true` and `disable-kube-proxy: true`.
The paste writes those into the VM's config, puts this manifest on the VM as `/var/lib/kit/cilium-lkg.yaml` with its
`.sha256` (root-only), and applies it once the API answers. A paste run against a cluster that still runs flannel
stops and says to rebuild it; it never converts a live node.

## Flux
`infrastructure/flux/standalone` has a Kustomization `cilium` (`./infrastructure/cilium/src`, never pruned) that
`hello` depends on. The objects are the ones the paste applied, so Flux adopts them with no change. A rerun of the
paste never reapplies the manifest over a Cilium that is there, so it can't downgrade one Git upgraded.

## Hubble
- Flows: `kubectl -n kube-system exec ds/cilium -- hubble observe --last 20` (add `--namespace <ns>` or `--verdict DROPPED`).
- UI: `kubectl -n kube-system port-forward svc/hubble-ui 12000:80`, then <http://localhost:12000>.

## Break-glass: the network is broken and Flux can't fix it
If a bad Cilium change took the network down, Flux may not be able to reach Git to undo it. From the VM's console
(no Service routing needed: `k3s kubectl` talks to the API on the node):
1. `sudo k3s kubectl -n flux-system patch kustomization cilium --type merge -p '{"spec":{"suspend":true}}'`
2. `sudo sha256sum -c /var/lib/kit/cilium-lkg.yaml.sha256`
3. `sudo k3s kubectl apply --server-side --force-conflicts -f /var/lib/kit/cilium-lkg.yaml`
4. `sudo k3s kubectl -n kube-system rollout status ds/cilium`, then `sudo k3s kubectl get nodes` shows Ready.
5. Fix Git (revert the change), then `sudo k3s kubectl -n flux-system patch kustomization cilium --type merge -p '{"spec":{"suspend":false}}'`.

The copy on the VM is the Cilium the paste installed. After Flux has upgraded Cilium, applying it is a downgrade: use
it only to get the network back, then let Git bring the version you want.

## Upgrading
A pull request that renders a new `install.yaml` (a new chart version in `tests/render.sh`), updates `SHA256SUMS`, and
changes the paste's pin to the same hash, together. CI renders it again and runs it on a throwaway K3s.
