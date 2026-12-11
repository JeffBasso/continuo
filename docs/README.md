# Docs

Architecture, the four layers, the principles, the overlay guide and security will live here. For now:

- **Layers:** see the [top-level README](../README.md#the-four-layers).
- **Security:** each component's release carries a `SHA256SUMS`, and every paste checks the file's hash before it
  runs anything. Nothing personal is published here: hosts, addresses and keys belong in your private overlay (see
  [overlay-example](../overlay-example/)).
- **Tests:** every component Flux delivers has cluster tests in its `tests/chainsaw/` folder, run with
  [Chainsaw](https://kyverno.github.io/chainsaw/). On every commit to `main`, `.github/workflows/chainsaw.yml` brings up a
  throwaway K3s with the pinned Flux (`.github/pins.env`), holds Flux at that commit, and runs them all; the commit's
  `chainsaw` status says how it went. Only a commit with `chainsaw: success` should go to a production cluster.
