# operator

The programs of Aviary's own namespace on a cluster, `aviary-system`. The operator turns a `Run` into pods and
rules and removes them. The relay is the only way in. The check says at install whether the cluster enforces
its network rules.

## What is here

| Path | Content |
|---|---|
| [`runs/`](runs/README.md) | The life of a run: namespace, keys of the link, rules, pods, end, removal |
| [`relay/`](relay/README.md) | Passes bytes between a client and a keeper or the core |
| [`netcheck/`](netcheck/README.md) | Does the cluster enforce NetworkPolicy? |
| [`cmd/`](cmd/README.md) | The three programs |
| [`charttest/`](charttest/README.md) | Tests of the [chart](../../chart/README.md): rights, rules, pods |
| [`apitest/`](apitest/README.md) | The chart against a real API server on this machine (`make test-api`) |
| [`internal/`](internal/README.md) | A helper of the tests |

## How to use it

```sh
cd go/operator && GOWORK=off go build -o ../../.build/go/ ./cmd/...
```

The programs run in a cluster, installed by the [chart](../../chart/README.md).

## The admission part

It is three `ValidatingAdmissionPolicy` objects of the chart and no program: not every cluster gives the right
to make a webhook, and a rule inside the API server cannot be down. The operator checks as a dry run that all three hold,
and starts no run while one does not. It also takes no `Run` and no `RunAccess` that is older than the rule on them.

## Depends on / used by

- [`go/kinds`](../kinds/README.md), [`go/link`](../link/README.md) and [`go/run`](../run/README.md).
- Tests give what the operator writes to [`go/keeper`](../keeper/README.md) and to `check.py` of [`deploy/pod`](../../deploy/pod/README.md).
- `controller-runtime` 0.25.3 and the Kubernetes libraries 0.37, all Apache-2.0. What they bring is under
  Apache-2.0, MIT, BSD or ISC.
- Tests also use `k8s.io/apiserver`, which `controller-runtime` brings: it has the code that evaluates the
  admission policies. No program links it for that.

## Rules here

- The operator has the rights of the chart's one ClusterRole. The tests of `runs` give the code exactly these
  rights, so a new call without a right fails there.
- It never reads a Secret, except one that a `Run` names, in a namespace whose owner allowed it.
- No state outside the cluster's objects. Every step can be done again after a crash.

## Tests

```sh
cd go/operator && GOWORK=off go test ./...
```

They need `helm` and `python3`, and use no cluster. A test against a real API server is behind the build tag `envtest`. It
needs `etcd` and `kube-apiserver` in `KUBEBUILDER_ASSETS`, and **it has not run yet**:

```sh
GOWORK=off go test -tags envtest -run TestAgainstAnAPIServer ./runs
```

## Not finished

- No image is built.
- A prompt and an environment are not taken from a Kubernetes Secret.
- Nothing ran on a cluster.
