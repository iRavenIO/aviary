# v1alpha1

The Go types of `Run`, `RunAccess` and `ClusterPolicy`. The comments that begin with `+kubebuilder` become
the checks of the definitions in [`../crd`](../crd/README.md).

| File | Content |
|---|---|
| `run.go` | `Run`, its request and its status |
| `runaccess.go` | `RunAccess`, `ExpiresAt`, the verbs `use` and `deleterecords` on `runs` |
| `clusterpolicy.go` | `ClusterPolicy` with `secrets` (`allow` or `refuse`, which is also the value without it), and the label and the annotation with which a Secret allows its use |
| `register.go`, `doc.go` | The group, `AddToScheme` |
| `zz_generated.deepcopy.go` | Generated |

```go
scheme := runtime.NewScheme()
err := v1alpha1.AddToScheme(scheme)
```

Rules, tests and what is open: [`go/kinds`](../README.md).
