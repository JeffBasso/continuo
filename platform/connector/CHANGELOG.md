# Changelog: connector

Releases are tagged `connector-v<n>`.

## Unreleased
- First release: namespace `kit-connector`, the read-only account `kit-connector-reader` (nodes, pods, namespaces and
  Flux's objects; no Secrets, logs, exec or writes), and ConfigMap `connector-permissions-default`, the Build Kit
  connector's public permission template: every group read, nothing writes.
