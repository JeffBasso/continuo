# Changelog: hello

Releases are tagged `hello-v<n>`.

## Unreleased
- `app/`: hello's own small Python app, instrumented with OpenTelemetry, and its image
  `ghcr.io/jeffbasso/continuo/hello`. The Deployment still runs `http-echo`; a later change pins the image.
- First release: `hashicorp/http-echo` 1.0, pinned by digest, with `HELLO_TEXT` and `HELLO_REPLICAS`.
- Cluster test `tests/chainsaw/answers`: the Deployment is Available and the Service answers with `HELLO_TEXT`.
