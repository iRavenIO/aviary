# templates

| File | Content |
|---|---|
| `_helpers.tpl` | The check of the values, and what several files share |
| `crds.yaml` | The kinds, from [`../files/crds`](../files/crds/README.md) |
| `admission.yaml` | The three rules of the cluster |
| `clusterpolicy.yaml` | The `ClusterPolicy`, out of `clusterPolicy` of the values |
| `rights.yaml` | Accounts, the ClusterRole, the Roles of `aviary-system` |
| `system.yaml` | Operator, relay, and the core with its volume and its address |
| `network.yaml` | The network rules of `aviary-system` |
| `netcheck.yaml` | The check before an install or an upgrade |

To read the result:

```sh
helm template aviary chart --namespace aviary-system --values my-values.yaml
```

The rules of the chart and its tests are in [`chart`](../README.md).
