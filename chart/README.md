# chart

The Helm chart that installs Aviary on a Kubernetes cluster, for the administrator of that cluster. The cluster edition is a
preview: it was tried on one test cluster with small programs. The chart of a release, `aviary-chart-N.N.N.tgz`, names its images by
digest in `ghcr.io/iravenio`. In this folder the names are empty.

## What it installs

| Thing | Why |
|---|---|
| Three kinds: `Run`, `RunAccess`, `ClusterPolicy` | [`go/kinds`](../go/kinds/README.md) |
| The operator and the relay in `aviary-system` | [`go/operator`](../go/operator/README.md) |
| One ClusterRole, `aviary`, for the operator only | It makes namespaces and pods of runs |
| `aviary-runs`, a rule on our own kinds | Refuses a false `createdBy`, a change of it or of `requestDigest`, a status by anybody but the operator, a Secret that the caller may not read, and a role that he does not hold. Only the operator takes the finalizer off a `Run` |
| `aviary-namespaces` and `aviary-operator`, rules on the operator's account only | The operator makes and removes only namespaces named `aviary-run-...`, and writes only there. Its pods share nothing with the node, have no token, mount only Secrets and empty folders, and only the container of the program gets four named capabilities |
| Network rules for `aviary-system` | Everything closed; the operator reaches only the API server; the relay only the core (no way to a keeper yet); only the API server reaches the relay, and only the relay and named ranges the core's port for clients |
| The core: one pod, its volume, service, account and rights | It keeps the log and the files of all runs. It reads ConfigMaps and accesses in `aviary-system`, and changes only `core-keys`, with its mark in it. No Secret by the API: its three keys are mounted. The volume stays after `helm uninstall` |

The rules are `ValidatingAdmissionPolicy` objects, which the API server evaluates itself. They need Kubernetes 1.30.

**Before it installs or changes anything it checks that the cluster enforces NetworkPolicy**, and stops when it does
not. The reason is in the log of the Job `netcheck`.

## How to use it

First make the keys of the core, and keep a copy of them elsewhere. Without `store-key` nothing on the volume opens again:

```sh
mkdir -m 700 core-keys && aviary-core make-keys core-keys     # shows the fingerprint that clients compare
kubectl create namespace aviary-system
kubectl -n aviary-system create secret generic aviary-core-keys --from-file=core-keys
```

```sh
helm install aviary chart --namespace aviary-system --create-namespace --values my-values.yaml
```

```yaml
image: registry.example.com/aviary/system@sha256:...
keeperImage: registry.example.com/aviary/keeper@sha256:...
maxRuns: 2
network:
  clusterRanges: [10.42.0.0/16, 10.43.0.0/16, 192.0.2.0/24]   # pods, services and nodes
  apiServer: {ranges: [192.0.2.10/32], ports: [6443]}
clusterPolicy:   # the spec of the ClusterPolicy, the rules for all runs
  outsideTarget: "198.51.100.7:443"   # an address of the internet that answers
  levels: [{name: vm, runtimeClass: kata-qemu-runtime-rs}]
  images: [{name: base, reference: "registry.example.com/aviary/base@sha256:...", for: [command]}]
relay:
  clientRanges: [192.0.2.10/32]   # the control plane, as a pod sees it; on one node also the bridge of its pods
clients: [{kind: Group, name: team-a, apiGroup: rbac.authorization.k8s.io}]
```

**An address of the internet.** Each run proves that its machine does not reach the API server, the core, a kubelet or the
internet. For the last one you name an address where somebody listens, best a server of your own: as
`clusterPolicy.outsideTarget`. The chart writes it into the `ClusterPolicy` and opens the operator's way there. While it, the API
server or the core does not answer, no run starts, and the condition `KeeperCanStart` of the `Run` says why.

**The volume of the core.** `core.volume.size` is 50Gi and `core.volume.storageClass` the default of the cluster. Results stay
`core.resultDays` days after the end of their run, 30 when nothing is named. One core runs at a time, so an upgrade stops it for a
moment; the keepers wait and go on.

**Clients of the core.** `core.clientRanges` names who may reach port 8443 of the service `core` without the relay. Empty, the default:
nobody. The service has an address inside the cluster only; the chart opens no way in from outside.

**Other policies of the cluster** must let three objects pass that the operator tries as a dry run, so that nothing is
written: the Run `aviary-system/self-test`, the ConfigMap `aviary-system/aviary-self-test` and the Namespace
`aviary-self-test`, which has the label `aviary.iraven.io/managed: "true"`. The rules of this chart refuse them, and that is how the operator knows that they hold. When
another policy refuses first, no run starts, and the operator's log names that policy.

**A private registry.** `imagePullSecrets` serves the pods of the system. For the pods of the runs name a Secret of `aviary-system`
as `runPullSecret`. The operator mounts it and puts a copy named `registry` into the namespace of each run, where only the kubelet
uses it: no pod mounts it. Give it an account that can only pull. For the level `vm` make the same Secret under the name `registry` in
the namespace `aviary-check` yourself, because the operator writes no Secret there. A new password needs a restart of the operator.

**A ceiling.** At most `maxRuns` runs live at once, and each has the size of `clusterPolicy.machine` plus its keeper (at most 4 CPU and
1Gi, in use far less). `systemCPULimit` holds each pod of the system to that much CPU; their memory always has a limit.

**The first minute.** A `Run` or a `RunAccess` that was created before the rule `aviary-runs`, or in the first minute
after it, is refused: nobody checked who created it. Create it again.

**The rules for all runs** are the `ClusterPolicy` named `aviary`. The chart makes it from `clusterPolicy`. Change the values
and upgrade; do not change the object, since the operator's network rule is made from the same value. On the first install a
hook makes it after the kinds. The first upgrade makes it anew, and from then on it is an ordinary object of the release; a run
that is started in the moment between waits for it. The keeper applies `policy` to each run and refuses a key that it cannot
carry out. `guardExceptions` (`host`, `port` and `reason`) names services that a run may reach although the guard closes them. A
run gets root only at the level `vm` with `root: allow`.

People need rights in their own namespace, given by its owner:

```yaml
kind: Role
apiVersion: rbac.authorization.k8s.io/v1
metadata: {name: aviary-runs, namespace: team}
rules:
  - {apiGroups: [aviary.iraven.io], resources: [runs], verbs: [create, get, list, watch, patch, delete, use]}
  - {apiGroups: [aviary.iraven.io], resources: [runaccesses], verbs: [create, get, list, delete]}
```

`patch` is for taking back a run that has not begun: `spec.stop: true`. The kind and the rule `aviary-runs` let nobody
change anything else of the request, and two may set `stop` (the rule `aviary-runs`):
the creator of the run, and a holder of the namespace's administrator role. That role is the one with the verb
`stopothers` on `runs`, which nobody has unless somebody gives it:

```yaml
kind: Role
apiVersion: rbac.authorization.k8s.io/v1
metadata: {name: aviary-admins, namespace: team}
rules:
  - {apiGroups: [aviary.iraven.io], resources: [runs], verbs: [get, list, watch, patch, stopothers]}
```

`deleterecords` on `runs` also lets a person remove the records of a run.

Who created a run can remove its results without that right, with `use` alone: `aviary-run remove-results <run>`. The records
stay, and the bodies they name stay with them. A backup of the core's volume keeps its copies until the backup is deleted.

### How long a right still works after it was taken away

A session to a run is opened with the caller's token for the Kubernetes API, and from then on it lives by its `RunAccess`.
Measured against a real API server (`TestASessionOnAnAPIServerOutlivesItsToken`):

| What ends | New connections | A session that is open |
|---|---|---|
| The time of the token | Refused about 70 seconds later: the API server allows a minute and remembers a token for 10 seconds | Goes on, in both directions, until its access ends |
| The account of the token | Refused after about 15 seconds | Goes on, in both directions, until its access ends |
| The right `use`, or the right on `relay:session` | No new access, or no way to the relay | Goes on as well |
| The `RunAccess` is deleted, or its `validMinutes` are over | Refused | Ends within about 20 seconds: the core looks every 15 |

The row on rights was not measured on its own: the core asks the Kubernetes API for no right while a session is open.

So a person whose right was taken away can use an open session until the access ends, 24 hours after it was made at most. To end it at
once, delete that person's `RunAccess` objects:

```sh
kubectl get runaccesses -n team -o custom-columns=NAME:.metadata.name,BY:.spec.createdBy
kubectl delete runaccess -n team <name>
```

### Keys for runs

`clusterPolicy.secrets` says which keys a run may have. Without it, none.

**`sealed`: a person gives a run a key of their own.** The `aviary-run` of the person seals the value, and only the gateway of that one run
can open it. No object of the cluster and no database has it. The run waits 10 minutes for it. Who can change the images or the
pods of Aviary, or is root on the node of the gateway, can still reach it
([ADR 0022](../docs/adr/0022-a-sealed-key-for-one-run.md)). The run has to be made with `aviary-run` or the run API, not with
`kubectl`.

**`allow`: also keys from Kubernetes Secrets.** A run can name one: a key that the gateway puts into requests, or the login of a
private clone. Every such run is refused until the administrator sets `clusterPolicy.secrets: allow`. Before he does:

1. **Encryption at rest.** Turn it on and encrypt the existing Secrets again. On k3s, `k3s secrets-encrypt status` on
   each server says whether it is on. Aviary cannot check it, so `allow` is the administrator's statement that it is.
   Without it the keys are readable in the data store and in its backups.
   What it does not cover: k3s keeps the key for it on the same server, so somebody with full rights there still reads the
   Secrets. A backup made before you turned it on stays readable. Whoever may `get` a Secret sees its value as before.
2. **Audit log.** The API server must record Secrets at the level `Metadata` at most. A higher level writes values.
3. **Rights.** The operator has no right to read Secrets by its ClusterRole. The owner of a namespace gives it `get` on
   each Secret by its name, never on all of them.

The values of one run are copied into its namespace, where only the injector mounts them, and the copy goes with the
namespace. Whoever has a cluster-wide right to Secrets can read it while the run lives. A change or a removal of the
team's Secret does not reach a running run. A key that leaked is revoked at its provider first.

```yaml
kind: Role
apiVersion: rbac.authorization.k8s.io/v1
metadata: {name: aviary-key-anthropic, namespace: team}
rules:
  - {apiGroups: [""], resources: [secrets], resourceNames: [anthropic], verbs: [get]}
---
kind: RoleBinding
apiVersion: rbac.authorization.k8s.io/v1
metadata: {name: aviary-key-anthropic, namespace: team}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: aviary-key-anthropic}
subjects: [{kind: ServiceAccount, name: aviary-operator, namespace: aviary-system}]
```

A secret has one host, and its value is 8 to 16384 characters of ASCII without spaces and ends of lines: a value from
`--from-file` often ends with a line end, and such a run is refused. Where `sharedNode` is on, a run with a secret or with a login for a clone is refused below the
level `vm`, and the keeper of such a run never stands on a node with the container of a run that shares the kernel. A
prompt and an environment are not taken from a Secret.

For a `Run` that names a Kubernetes Secret, three things are needed:

1. Whoever creates the `Run` may `get` that Secret.
2. The owner of the namespace lets `system:serviceaccount:aviary-system:aviary-operator` `get` that one Secret.
3. The Secret has the label `aviary.iraven.io/allow: use`. For a secret that goes into requests it also has the
   annotation `aviary.iraven.io/hosts: "git.example.com"`.

**A private repository.** The `Run` names a Secret with one value `name:token` beside the address:

```yaml
inputs:
  files: {kind: git, url: "https://git.example.com/team/app.git", kubernetesSecret: {name: git, key: login}}
```

The same three things hold, and the annotation has to name the host of the address, with the port when it is not 443.
Only the injector gets the value, for this one host. The machine of the program never gets it.

## The level `vm`

Offer it with a RuntimeClass of Kata Containers that the cluster has; the chart installs none:

```yaml
clusterPolicy:
  levels: [{name: vm, runtimeClass: kata-qemu-runtime-rs}]
  images: [{name: base, reference: "registry.example.com/aviary/base@sha256:...", for: [command], architectures: [amd64]}]
  root: never   # or allow; ask denies for now
```

The chart then makes the namespace `aviary-check`, where the operator looks at each node. `kubectl get clusterpolicy
aviary -o yaml` shows the result in `status.nodes`. This has not run on a cluster.

## What is here

| Path | Content |
|---|---|
| `values.yaml` | Every value, with its meaning |
| [`templates/`](templates/README.md) | The objects |
| [`files/`](files/README.md) | The definitions of the kinds |

## Rules here

- One ClusterRole, no `*`, and no right to read Secrets. The admission rules keep their four names (`aviary`,
  `aviary-operator`, `aviary-namespaces`, `aviary-runs`), so that an account limited by name can install the chart.
- A new right of the operator needs its resource in `aviary-operator`. A test compares.
- The chart goes into `aviary-system` only: the rules name it.
- `helm uninstall` keeps the kinds, the runs and the rule `aviary-runs`: without the rule, what is created meanwhile would
  be trusted after the next install. End the runs before: afterwards nobody removes their namespaces, and the rule lets
  nobody else take their finalizer off. An administrator who wants all gone removes the rule and its binding himself.
- **Use Kubernetes 1.33 or later.** Before it, a namespace on its way out may lose its NetworkPolicies while its pods still run
  (CVE-2024-7598). So the operator removes all pods of a run first, and the namespace when they are gone. A pod on a dead node
  does not go. From 1.33 on the operator then removes the namespace after five minutes. When the namespace is still there five
  minutes later, the `Run` has `NamespaceRemoved: False` with its name: a copy of a key can still be in it, so revoke the key
  at its provider or remove the node. On an older cluster it leaves the
  namespace, writes the condition `NamespaceRemoved: False` with the reason into the `Run`, and logs it. The run is over for
  its client, and a deleted `Run` goes. Bring the node back or remove it from the cluster, and the namespace goes too. Until
  then it counts for `maxRuns`.
- A pod of a run may have only what `aviary-operator` names. A new need of the operator goes into the rule first. A cluster
  that puts its own containers into every pod has to leave out the namespaces with `aviary.iraven.io/managed: "true"`.

<!-- source only -->
## Tests

```sh
cd go/operator && GOWORK=off go test ./charttest ./runs
```

<!-- end source only -->
## Not finished

- Ran as a whole on one cluster only, at the level `container` and with small programs.
- Installing Kata, and a check that nodes for agents below `vm` carry no keeper; the pods themselves refuse
  to share a node.
- The ClusterRole reads the rule `aviary-runs` and its binding by name. An account that installs with rights limited by name has to be allowed that.
- Reading the status of the `ClusterPolicy` needs a cluster-wide right that this chart gives to nobody, since it has
  one ClusterRole. The cluster's administrator gives `get` on `clusterpolicies`.
