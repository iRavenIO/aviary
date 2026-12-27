# kinds

The Kubernetes kinds of Aviary on a cluster, as Go types and as CustomResourceDefinitions. The group is
`aviary.iraven.io`, the version `v1alpha1`.

| Kind | Where | Says |
|---|---|---|
| `Run` | The namespace of whoever asks | What is asked, without content: digests and names of Secrets. The status is the operator's |
| `RunAccess` | Beside its `Run`; in `aviary-system` for a run whose object is gone | One client key, one role, a time in minutes |
| `ClusterPolicy` | The cluster; one, named `aviary` | The cluster's policy, levels, images, readers, exceptions of the guard, and whether runs may name Secrets |

## What is here

| Path | Content |
|---|---|
| [`v1alpha1/`](v1alpha1/README.md) | The types. Edit these |
| [`crd/`](crd/README.md) | The definitions, made from the types |
| [`tools/`](tools/README.md) | The pinned generator |
| `generate.go` | `go generate`, and `CRDs`: the files of `crd/` inside a program |
| `crds_test.go` | Checks the definitions with the code of an API server |

## How to use it

```yaml
apiVersion: aviary.iraven.io/v1alpha1
kind: Run
metadata: {name: build, namespace: team}
spec:
  createdBy: ann            # your own name; `kubectl auth whoami` shows it
  program: {kind: command, argv: [make, test]}
  interaction: none
  life: task
```

After a change of a type:

```sh
cd go/kinds && GOWORK=off go generate .
cp crd/aviary.iraven.io_*.yaml ../../chart/files/crds/
```

## Decisions

- **The client writes its own name** into `createdBy`, and a rule of the cluster refuses any other
  ([chart](../../chart/README.md)). Such a rule can refuse and not write, and it needs no service of ours.
- **`validMinutes` and not a date.** The API server sets the time of creation, so nobody gets more than a day.
- **A `RunAccess` names the uid of its `Run`.** A later `Run` of the same name is another run.
- **Roles are `use` and `delete`**, as the run API grants today.
- **A policy document has at most 262,144 characters**, less than the 1 MiB of the run API. It is copied into a
  ConfigMap, which cannot be larger than 1 MiB, and a character can be four bytes.
- **An exception of the guard is a name**, never an address, the API server or a service of `aviary-system`.
- **Names of settings are not checked here.** An API server cannot check the names of members whose values
  have no type. The keeper checks them.

## Depends on / used by

- `k8s.io/apimachinery` and `k8s.io/apiextensions-apiserver`, version 0.37: the newest that builds with Go 1.26
  and that `controller-runtime` is made for. Version 0.38 needs Go 1.27.
- Used by [`go/operator`](../operator/README.md) and the [chart](../../chart/README.md).

## Rules here

- The words of states, levels and reasons are those of [`api/run/v1`](../../api/run/v1/README.md). A test compares.
- The request of a `Run` never changes. No member of it holds a prompt, an environment or a secret.
- Never edit `crd/` or `zz_generated.deepcopy.go`.

## Tests

```sh
cd go/kinds && GOWORK=off go test ./...
```

The first run downloads the generator. No cluster is used.

## Not finished

- Webhook notices, network rules of the caller and a pushed branch are "not offered" and have no member.
- `cut_off` is a state that nobody writes yet: only the keeper and the core know it.
