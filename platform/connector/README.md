# connector

The build kit connector's side of the cluster: what lets the kit answer an assistant's questions about this cluster
without being able to change it.

- **Namespace** `kit-connector`.
- **Account** `kit-connector-reader`, with its token in Secret `kit-connector-reader-token`. The kit's setup reads that
  token once, with the cluster's admin sign-in, and keeps it on the PC; the kit never uses the admin sign-in after that.
- **What the account can do**: `get`, `list` and `watch` nodes, pods and namespaces, and Flux's GitRepositories,
  Kustomizations and HelmReleases; and `get` the two ConfigMaps `connector-permissions` and
  `connector-permissions-default` in `kit-connector`, by name.
- **What it can't do**: read Secrets, any other ConfigMap, or pod logs; run commands in a pod; create, change or delete
  anything. It's read-only.
- **The template** ConfigMap `connector-permissions-default`, key `permissions.yaml`: every group `read` for every
  assistant, so nothing writes. It's the kit's `kit/connector/default-permissions.yaml`, byte for byte.

## Your own permissions

Put your own file in a private ConfigMap `connector-permissions` in `kit-connector`, same key `permissions.yaml`. When
it's there it replaces the template whole: nothing is merged from the template, so that one file always tells the full
story. The kit reads it from prod every 30 seconds.

## Test

`tests/chainsaw/read-only/chainsaw-test.yaml` applies `src/` and asks the API server, with `kubectl auth can-i`, what the
account may do: yes to the reads above, no to Secrets, logs, exec, other ConfigMaps and every write.
