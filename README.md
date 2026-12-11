# Continuo

**Start here: [the bootstrap](infrastructure/bootstrap/).** One paste takes a Windows PC (Hyper-V) or a Proxmox VE
host to a working single-node Kubernetes cluster that Claude can drive.

Continuo is a self-hosted platform for building things with Claude: a Kubernetes cluster on your own hardware, the
off-the-shelf apps that run on it, the workflows built on those apps, and plugins for the work itself (circuit
boards, enclosures and the like). Everything here is public and generic; what is yours (hosts, addresses, keys,
choices) lives in a private overlay repo of your own.

## The four layers
Built bottom-up, each layer on the one below:

1. **[Infrastructure](infrastructure/):** hardware to a running cluster.
2. **[Apps](apps/):** off-the-shelf apps on the cluster.
3. **[Platform](platform/):** workflows and services built on those apps.
4. **[Plugins](plugins/):** PCB design, enclosures and the like, on the platform.

## Components
| Component | Layer | What it does |
|---|---|---|
| [bootstrap](infrastructure/bootstrap/) | Infrastructure | the one paste: Hyper-V or Proxmox to K3s, with a Kubernetes MCP server for Claude |
| [cilium](infrastructure/cilium/) | Infrastructure | the cluster's network, in place of flannel and kube-proxy, with Hubble to see the flows |
| [flux](infrastructure/flux/) | Infrastructure | Flux, which the paste installs last: from then on the cluster follows Git |
| [hello](apps/hello/) | Apps | a one-line web server that proves the cluster follows Git |

Each component folder has the same shape: `README.md`, `src/`, `tests/` and `CHANGELOG.md`. Each one releases on its
own, with tags `<component>-v<n>` (for example `bootstrap-v12`); component names are unique across the repo.

Also here: [docs](docs/) (architecture, principles, security) and [overlay-example](overlay-example/) (what a
personal overlay looks like, placeholders only).

## Licence
MIT; see [LICENSE](LICENSE). A folder with its own `LICENSE` uses that one instead.
