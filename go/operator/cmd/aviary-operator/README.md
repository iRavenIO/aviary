# aviary-operator

Watches the `Run` objects of a cluster. The work is in [`runs`](../../runs/README.md); the
[chart](../../../../chart/README.md) starts it.

| Option | Says |
|---|---|
| `--keeper-image` | The image of a keeper pod, with a digest. Required |
| `--max-runs` | How many runs may live at once. Required |
| `--cluster-range` | A range that no run reaches: pods, services, nodes. Repeat it. Required |
| `--api-server-range` | An address of the API server. No exception opens it. Repeat it. Required |
| `--system-namespace` | `aviary-system` |

One copy works at a time, by a lease. `:8081/healthz` answers while it lives.
