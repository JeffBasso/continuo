# Changelog: hello

Releases are tagged `hello-v<n>`.

## Unreleased
- hello is its own small Python app (`app/`), instrumented with OpenTelemetry, in place of `http-echo`. It answers the
  same text, sends traces and metrics to the cluster's collector and logs one JSON line per request, each with the ids
  of its trace. Image `ghcr.io/jeffbasso/continuo/hello`, pinned by digest. Memory limit 96 MiB (was 32).
- The `hello` namespace may send telemetry (`kit.telemetry/client=true`).
- First release: `hashicorp/http-echo` 1.0, pinned by digest, with `HELLO_TEXT` and `HELLO_REPLICAS`.
- Cluster test `tests/chainsaw/answers`: the Deployment is Available and the Service answers with `HELLO_TEXT`.
