# runs

Follows each `Run` from its creation to its removal. Used by [`aviary-operator`](../cmd/aviary-operator/README.md).

| File | Content |
|---|---|
| `names.go` | Names, labels, ports, times, `Config` |
| `runs.go` | `Runs`: the main loop, the first keeper, the ceiling, the end, the removal |
| `later.go` | What follows a lost keeper: the next one, or waiting for a silent node |
| `place.go` | Level and image out of the `ClusterPolicy`; what the place lacks is refused |
| `objects.go` | What the core reads, who may enter, and the check of Secrets that a `Run` names |
| `keysource.go` | `KeySource`: a value that a `Run` names and the hosts its store allows; the one for Kubernetes Secrets |
| `told.go` | `run.json`, what the keeper is told, and the keys of the three pods |
| `network.go` | The network rules of a run |
| `pods.go` | The keeper pod and the pod of the program |
| `walls.go` | What a machine must not reach, who confirmed it, and the probe pod |
| `report.go` | The end of a run as its keeper reports it, and who reached a closed part of the keeper. An end that the first keeper told is kept as the condition `KeeperWord` and shown to the core as `keeper_end` |
| `others.go` | `Accesses`, `Leftovers`, `Place`: old accesses, forgotten namespaces, the status of the policy |
| `holds.go` | `Guard`: do the rules of the cluster hold? |
| `asked.go` | What a request asks for that this version does not give: root, and services inside the cluster |
| `setup.go` | Watches, and what is kept in memory |

## The life of a run

| State | Until |
|---|---|
| `preparing` | The keeper listens and the machine has spoken to it. At most 10 minutes. The keeper holds all later limits |
| `waiting` | All that the run named has arrived at the keeper |
| `starting` | The program runs |
| `running` | The keeper told the end |

The state follows the probes of the two pods and goes forward only: `aviary-keeper health` and `aviary-guest probe`, each with
`started` and `ready`. The answers of the machine come from the machine, so the state is shown and allows nothing. The keeper
goes by its link, and the core by the log.

After the end the other pods go, then the namespace, and the `Run` after 24 hours. When a `Run` is deleted, its keeper gets
20 minutes to collect the result (`KeeperGrace` in [`go/run`](../../run/README.md)).

- Level, image and RuntimeClass are chosen once and kept in the status. A later change of the `ClusterPolicy` does not
  touch the run.
- The id of a run is made from the creation time of the `Run` and a hash of its uid. So a `Run` that lost its status gets its
  old id. When a keeper reaches the core, the core refuses it, no program starts, and the end says that the work may have run
  before. A `Run` made anew has another uid and starts. Still open: a run that began before this change, a copy that gives
  the `Run` a new uid, and a core that was put back too.
- **May the same work be given to another `Run`?** Only the failure `start_expired` says yes: see
  [below](#a-run-that-must-not-start-twice).
- A keeper is over when its container `keeper` ended, also when a helper still runs. When it told no end and the machine
  did not run yet, the run ends as `not_started`.
- **Later keepers.** Otherwise the next keeper starts, with the next number, a new key for the core and the same key for the
  link. It starts no program and has no helper: it collects the result and writes the end. A run gets three keepers in all, and
  none without its machine, after a word that was read, or after it was taken back. Then it ends as `keeper_lost`.
- **Not on the last free node.** A keeper goes first to a node that has a keeper or the core, as no container of a run
  comes there. Otherwise it could take the only node that its own run can have.
- **Never two at once.** The next one starts when the pod of the last is gone and its node answers or was removed from the
  cluster. All have the name `keeper`, so the API server refuses a second. While the node is silent, or the pod does not go five
  minutes after its time, the run waits with the condition `KeeperAnswers: False`, for 25 hours at most: no pod lives longer.
- **Taken back.** A run that has not begun ends as `stopped` when somebody sets `spec.stop`. It stays for
  its day, so that a repeat of its request finds it. The rule `aviary-runs` refuses it for a run that has begun.
- Keys from Kubernetes Secrets: without `secrets: allow` in the `ClusterPolicy` every run that has a secret, or names a
  Kubernetes Secret, is refused before anything is read. A secret has one host. Where `sharedNode` is on, a secret and
  the login of a clone are refused below the level `vm`, and a keeper that carries one stays off every node with a
  container of a run that shares the kernel. A prompt or an environment from a Secret is refused with `not_offered`. The value
  of a secret is checked before the copy: 8 to 16384 characters of visible ASCII.
- The keys and the login of a private clone go into one immutable Secret of the run's namespace, `given`. A start that is
  tried again uses it as it is (condition `KeyCopied`), and one that Aviary did not make is refused. Only the
  injector of the first keeper mounts it, with `--given`. A later change of the source does not reach the run, and the
  copy goes with the namespace. What the API server says about a Secret that it does not take is not passed on.
- The namespace goes only when no pod is left (CVE-2024-7598). For a pod on a dead node this holds before Kubernetes 1.33
  only: there the namespace stays and the `Run` has the condition `NamespaceRemoved: False`. From 1.33 on the cluster
  itself removes the pods first, so the operator removes the namespace after the five minutes. A namespace that is on its
  way out for longer than that does not hold the `Run`, but the `Run` has `NamespaceRemoved: False` with its name.
- When the machine is gone, the keeper has two minutes from that moment to report.


## A run that must not start twice

A cluster's database can go back, for example to a copy, and then a `Run` looks as if its work had never begun. The core has a
database of its own and refuses the second start. Two members of the `Run` make that more exact:

| Member | What it does |
|---|---|
| `spec.startBefore` | After this time the run does not start. At most 30 days after the creation |
| `spec.startOnce` | A number of your own. Of all your `Run`s with the same number only the first starts, also when one was made anew |

Such a run ends as `not_started`, and `status.failure.code` says what you can rely on:

| Code | Meaning |
|---|---|
| `start_expired` | The time was over, and the core had never let the run start and never will. Nothing ran. The work may be given to another `Run` |
| `start_unknown` | The work may have run: the core has seen a start of this run or of its number, or nobody could ask the core in time |
| any other | Why it did not start. It promises nothing about an earlier start |

The operator does not decide this: also after the time it starts a keeper, which asks the core, and no program.

What stays open: when the cluster **and** the core went back to before the start, and the core does not notice it, nobody can know.
The core notices it by its [mark](../../core/README.md), which is not on its volume.
## Why the probe is a pod of its own

The probe shows that the cluster's rule around the machine holds, for as long as the run lives. It can be a part of no other pod:

- **Not of the machine's pod.** All containers of a pod have one network. Inside it the guest program has its own filter in the
  way, so what does not pass there says nothing about the cluster's rule. And the program could reach the probe and its key.
- **Not of the keeper's pod.** The keeper is allowed to go out, by another rule, and below the level `vm` it stands on another
  node. Each node enforces a rule by itself.
- **Not of one pod for all runs of a node.** The rule belongs to the namespace of one run. The probe has to stand in that
  namespace, with the label of the machine, to be held by it.

It asks for 5 thousandths of a processor and 16 MiB.

## How long a start takes

The keeper writes one record after the program started: kind `system`, note `stages`, with the time of each stage in
milliseconds. Each goes from the end of the one before, so together (`ms`) they are the whole time from the creation of the `Run`.

| Stage | It ends when |
|---|---|
| `namespace` | The operator has made the namespace, its rules and all that the keeper needs |
| `gateway` | The keeper's pod runs and its three helpers are there |
| `machine` | The pod of the program runs, and its guest program has answered |
| `proof` | The machine has its network, and the walls are proven |
| `files` | The machine has the files and every other input. Waiting for a client is in here |
| `program` | The program runs |

Two clocks are in it: the operator's for the first stage, and that of the keeper's node for all others. The creation time
has whole seconds, so the first stage can be up to a second too long.

## What the pods get

The pods have the form of [`deploy/pod`](../../../deploy/pod/README.md), and a test runs the rules of its `check.py` over what the
operator makes. `run.json` has the form of `File` in [`go/keeper`](../../keeper/README.md). A test gives it to the keeper's own reader,
whole and damaged.

| Secret, with an ending of its own | Pod | Files |
|---|---|---|
| `keeper-run-...` | `keeper`, at `/etc/aviary` | `run.json`, `core.crt`, `core.key`; new for each keeper |
| `keeper-link-...` | `keeper`, at `/etc/aviary-link` | `tls.crt`, `tls.key`; the same for all keepers of a run |
| `given`, only with keys or a private clone | `injector` of the first `keeper`, at `/etc/aviary-given` | a file for each secret, `files.git` |
| `agent-link-...` | `agent`, at `/run/aviary/link` | `tls.crt`, `tls.key`, `keeper-pin`, `keeper-address` |
| `probe-link-...` | `probe`, at `/etc/aviary` | `tls.crt`, `tls.key` |

- Each pod has a key for the link, made for this run. The keeper has a second one, `core.key`, for the core only.
- `core` in `run.json` is the name of the core's service, port 8445, and the fingerprint of its seal keys. No keeper starts while
  the core has not shown them. The keeper sends its records there.
- At the end the keeper writes a message into `/dev/termination-log`: `message` in `report.go`. It ends with 0 (the
  program ended), 1 (it could not begin), 3 (the run failed), 4 (interrupted) or 5 (the log is not whole). With 5 the `Run` gets
  the condition `LogWhole: False`, also when no message can be read. Any other end counts as a death.
- A run can be root only at the level `vm` (see below). `sudo` cannot work, since the pod forbids more privileges. A run
  that asks for root (`run.guest.user: root`, or a command that begins with `sudo`, `su` or `doas`) where it cannot have it
  fails with that reason before anything is started.

## The level `vm`

Built and tested without a cluster. It has never run on one.

- **The check of the nodes** (`machines.go`). When the `ClusterPolicy` offers `vm` and the operator has a
  `--check-namespace` (the chart makes `aviary-check`), each node gets one probe pod of the RuntimeClass: `aviary-keeper
  kernel`, no root, no token, nothing of the node, two minutes, always removed. Two at a time, at most 64 nodes, again
  after an hour or when the node's boot id or kernel changes. A node passes when the handler of the class begins with
  `kata`, the node has the labels of the class and is ready, the probe pod is still as it was made, and it saw a kernel
  that is apart from its node's (`link.SharesKernel`: the keeper uses the same rule) and has no node's boot id. The
  result is `status.nodes` of the `ClusterPolicy`; a probe pod that the cluster refuses is written there, and nothing
  else of the status waits for it. A node that was not ready is looked at when it is again. A run whose only fault is
  that the reports are too old waits for the next look, 10 minutes at most.
- **A run** gets `vm` only with a report that passed, is younger than three hours and fits the node as it is now; with an
  image that names the node's processor (`architectures`); and on a node that holds the machine and the overhead of the
  RuntimeClass. Otherwise it is refused before any pod. There is no fallback. The machine is held to those nodes.
- **As made.** A machine that lost its RuntimeClass or its nodes ends the run.
- **Root** (`run.guest.user` = `root`): only at `vm` and with `root: allow` in the `ClusterPolicy`. `ask` denies, since a
  run on a cluster cannot ask a person yet. There is no `sudo`. The pod then gets a writable root file system and
  `CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `FSETID`, `SETFCAP`, `KILL`, `SETPCAP` beside its four; never privileged, nothing
  of the node. Before the program starts, the guest drops `NET_ADMIN`, `MKNOD` and `SETPCAP` on all its threads and
  checks that no thread of the pod has one; process 1 holds no right at all. Where that fails, the program does not
  start. From then on the guest starts no tool of the image: no packet count. The pod has no probe, since a probe runs
  a program of the image with all rights of the container; the state `running` and `startedAt` in the status of such a
  Run come early, before its program runs.
  The overhead takes no place from the ceiling on runs, which counts runs.

## The proof that the cluster's rule holds

A machine reaches port 7443 of its keeper and nothing else. Each run proves it, with `walls` in `run.json`:

- `others` are `api-server`, `system` (the core) and `internet` (`outsideTarget` of the `ClusterPolicy`); `nodes` are the
  kubelets of all nodes. `endpoints` say
  on which node the API server stands.
- A try that fails where nobody listens proves nothing. So the operator connects to each just before it starts a keeper
  and writes the time down. When one of `others` does not answer, no keeper starts, and the condition
  `KeeperCanStart` of the `Run` says which. A kubelet that does not answer is left out; the keeper then gives no root.
- The keeper itself has no way to the API server or to a kubelet, and no exception opens one.
- The pod `probe` stands on the machine's node behind the same rule (label `aviary.iraven.io/wall: machine`), tries
  all of it during the whole run and reports to port 7445.
- Port 7446 is the canary. The keeper's rule lets the machine and the probe in, their own rules do not. Both wait
  until it is closed before they try anything, because a cluster can set a rule a moment after a pod starts.
- When somebody reached a closed listener before the start, the message of the failed run says who (the probe, the
  machine, the keeper itself, a node or another address), which port, when, and how many reports of the probe had counted.
- The keeper decides: it refuses to start without a confirmation, with an old one, or without a report.
- The keeper gets `HOST_IP` too. Below the level `vm` it refuses a run whose machine stands on its own node, unless
  `sharedNode` of the `ClusterPolicy` allows it. It knows that node from the probe, so the operator also compares the
  node names of the two pods and ends such a run.
- `session.listen` in `run.json` and the port `session` of the keeper's service, 8443, are for the live calls. The core
  alone may come there. It learns `keeper_address` and, for an archive, `files` from `run-<uid>`.
- `cluster_policy`, `shared_node`, `guard_exceptions` and `closed` in `run.json` carry the `ClusterPolicy`: its document,
  whether a shared node is allowed, the services that this run needs, and what none of them opens (the API server, the
  nodes, link-local). The keeper adds itself, the core and the blocked addresses of the policy. An exception is told only
  when the run's own list of hosts, or the repository it clones, can mean its name.
- The machine and the probe find the address of their node in `HOST_IP`.

## What the core reads and writes

The core has rights in `aviary-system` only.

| ConfigMap | Content |
|---|---|
| `run-<uid>`, `run.json` | The run's id, its creator and `request_digest`, which the core signs together, the number and key of its present keeper, the keys that may enter, and `run`: the run in the form of the [run API](../../../api/run/v1/README.md), with its state and end, which the core shows to clients. A command above 256 KiB is not shown. `created_at` of the run and of each access is the API server's time of the object |
| `place`, `readers.json` | Who may read ended runs of others |
| `place`, `trusted_since` | The core takes no `RunAccess` from before this time |
| `core-keys`, `keys.json` | Written by the core: `[{"alg", "key_id"}]`, both keys. The operator puts them and their fingerprint into the status of the `ClusterPolicy` |
| `core-keys`, `mark.json` | The core's mark outside its volume. The operator may neither make nor change this ConfigMap |

A keeper and the core know each other by keys, without an authority:

- The pin of the key that the keeper has for the core, SHA-384 of the SubjectPublicKeyInfo, is `keeper_key` in the `run.json` of the core, beside the number
  `keeper`. The core takes no other, and refuses an older one from the moment it hears of the next.

The core must take no `RunAccess` at all when `place` is missing or cannot be read, and when `trusted_since` is missing, empty
or no time (RFC 3339). It then also shows nobody the runs of others. The operator does the same: while it does not know
since when the rule `aviary-runs` has been there, it starts no run and lets nobody enter one.

## Rules here

- What decides whether something is made or removed is asked at the API server (`Live`), not in memory.
- A namespace is removed only when its label, its name and its annotation all say that it is ours. Anybody can put
  a label on a namespace.
- The network rules are written before the first pod.
- A run has one keeper at a time, and only the first one starts the program.
- While the rule `aviary-runs` does not hold, no run starts and nobody enters one. The runs themselves go on.
- Our labels on the pods or namespaces of others count for nothing: a pod is kept from a node only for pods in the
  namespaces of runs, and for the core.

## Limits

- What this package makes was started for real by [`go/together`](../../together/README.md), without a cluster.
- Who deleted a `Run` is not known to the operator.

Tests and what is open: [`go/operator`](../README.md).
