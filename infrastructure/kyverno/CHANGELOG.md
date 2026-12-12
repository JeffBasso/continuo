# Changelog: kyverno

Releases are tagged `kyverno-v<n>`.

## Unreleased
- First release: Kyverno 1.20.0 from its release `install.yaml`, audit only and fail open, one replica of each
  controller, no cleanup controller, every image by digest, and the five system namespaces (`kube-system`,
  `kube-public`, `kube-node-lease`, `flux-system`, `kyverno`) left alone.
- 21 policies from kyverno/policies, as CEL `ValidatingPolicy`: every Pod Security Standards control (baseline and
  restricted) once, plus no `:latest` tag, images by digest, and resource requests and limits. NIST 800-53 tags where
  the match is plain.
- Offline tests (`tests/policy-tests.sh`): upstream's own cases for every policy, plus this component's.
- Cluster tests `tests/chainsaw/`: installed, webhooks, audit, background, excluded, containers.
