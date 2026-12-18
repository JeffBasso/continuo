# Observability

The cluster's telemetry: logs, traces and metrics in one ClickHouse, with [SigNoz](https://signoz.io) to look at them.
Nothing is installed from here yet. This folder holds the one image the install needs first.

## images/histogram-quantile
SigNoz's percentile queries call a small program, `histogram-quantile`. Its chart downloads that program from GitHub
every time ClickHouse starts, and doesn't check what it got. This image carries the same file (v0.0.1, linux/amd64),
checked by SHA-256 when the image is built. It runs as an init container and copies the program to
`/out/histogramQuantile`.

`.github/workflows/images.yml` builds it, runs `tests/image.sh` on it and pushes it to
`ghcr.io/jeffbasso/continuo/histogram-quantile`. The program is SigNoz's, under its own licence, which the image has at
`/LICENSE`.

## Licence
MIT; see the repo's [LICENSE](../../LICENSE).
