# Hello

The smallest app there is: a web server that answers every request with one line of text. It proves a cluster
follows Git: change its text or its replica count in Git and the cluster picks it up with no hand step.

`src/` holds a Deployment and a Service for the app in `app/`, its image `ghcr.io/jeffbasso/continuo/hello@sha256:...`
pinned by digest, running as a non-root user with a read-only root filesystem. The Flux Kustomization that applies it sets:

| Value | Default | What it does |
|---|---|---|
| `HELLO_TEXT` | `Hello from Continuo` | the reply |
| `HELLO_REPLICAS` | `1` | how many pods |

It mounts the Secret `hello-extra` at `/etc/hello-extra` when there is one, so an environment can prove its
encrypted secrets decrypt. With no such Secret it runs without it.

Try it: `kubectl -n hello port-forward svc/hello 8080:80`, then open `http://localhost:8080`.

## The app
`app/` is a small Python app that answers the text and shows how an app on this cluster reports itself.

- Every log line is one JSON object on stdout, with the `trace_id` and `span_id` of a span the app exports. Startup,
  shutdown and a crash have a short span of their own, `kit.lifecycle {event}`.
- It sends traces and metrics over OTLP to `OTEL_EXPORTER_OTLP_ENDPOINT`, the telemetry collector in `observability`.
  Its logs reach the store from stdout. Without the collector, or with it down, hello answers as usual: it doesn't
  depend on the telemetry stack in Flux.
- It never logs or sends an exception's message, a path or a header.
- `/slow` waits a second and `/fail` answers 500, to test telemetry with. Probe requests leave no trace.

`.github/workflows/images.yml` builds it, runs `tests/image.sh` on it and pushes it. To update a library, change
`app/requirements.in` and run the command in its first lines. A new image is pinned in `src/deployment.yaml` by
the digest that run prints.

## Releases
Tagged `hello-v<n>` when `src/` changes. What changed: [CHANGELOG.md](CHANGELOG.md).

## Licence
MIT; see the repo's [LICENSE](../../LICENSE).
