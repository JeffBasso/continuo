# Hello

The smallest app there is: a web server that answers every request with one line of text. It proves a cluster
follows Git: change its text or its replica count in Git and the cluster picks it up with no hand step.

`src/` holds a Deployment and a Service for `hashicorp/http-echo`, pinned by digest, running as a non-root user
with a read-only root filesystem. The Flux Kustomization that applies it sets:

| Value | Default | What it does |
|---|---|---|
| `HELLO_TEXT` | `Hello from Continuo` | the reply |
| `HELLO_REPLICAS` | `1` | how many pods |

It mounts the Secret `hello-extra` at `/etc/hello-extra` when there is one, so an environment can prove its
encrypted secrets decrypt. With no such Secret it runs without it.

Try it: `kubectl -n hello port-forward svc/hello 8080:80`, then open `http://localhost:8080`.

## Releases
Tagged `hello-v<n>` when `src/` changes. What changed: [CHANGELOG.md](CHANGELOG.md).

## Licence
MIT; see the repo's [LICENSE](../../LICENSE).
