# SigNoz's histogram-quantile v0.0.1, the program ClickHouse runs for SigNoz's percentile queries. SigNoz's chart
# downloads it from GitHub each time ClickHouse starts, with no hash check; this image carries the same file, checked.
# As an init container it copies the program into the folder mounted at /out, under the name ClickHouse looks for.
FROM docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028 AS fetch
ADD --checksum=sha256:33997073eb6d82b7be4f27f9fc8ec9e28a395e0f20674d5d54bb2fa28a75488d \
  https://github.com/SigNoz/signoz/releases/download/histogram-quantile%2Fv0.0.1/histogram-quantile_linux_amd64.tar.gz \
  /tmp/download.tar.gz
RUN mkdir /unpacked && tar -xzf /tmp/download.tar.gz -C /unpacked && chmod 0755 /unpacked/histogram-quantile

FROM docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
LABEL org.opencontainers.image.source=https://github.com/JeffBasso/continuo
LABEL org.opencontainers.image.description="SigNoz's histogram-quantile v0.0.1, checked by hash"
COPY --from=fetch /unpacked/histogram-quantile /unpacked/LICENSE /
USER 101:101
CMD ["cp", "/histogram-quantile", "/out/histogramQuantile"]
