# The telemetry MCP. Built, tested and pushed by this repo's .github/workflows/images.yml; nothing here comes from a
# moving tag, and pip takes only the wheels whose hashes requirements.txt lists.
FROM docker.io/library/python:3.14-slim-trixie@sha256:03d49e06b761277805c529646a538515c22d7b1e2240fc62b704b0e027a2ae2e
LABEL org.opencontainers.image.source=https://github.com/JeffBasso/continuo
LABEL org.opencontainers.image.description="telemetry-mcp: short answers about the cluster's logs, traces and metrics"
LABEL org.opencontainers.image.licenses=MIT
WORKDIR /app
COPY requirements.txt ./
RUN pip install --no-cache-dir --disable-pip-version-check --root-user-action=ignore \
      --require-hashes --only-binary :all: -r requirements.txt
COPY telemetry_mcp/ ./telemetry_mcp/
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
USER 65534:65534
EXPOSE 8080
ENTRYPOINT ["python", "-m", "telemetry_mcp"]
