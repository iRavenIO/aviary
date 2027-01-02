# together

Tests that start the programs of a run on a cluster as processes of their own and let a run go through, without
Kubernetes. Each program has its own tests beside it; here is what only shows when they meet.

## What is here

| File | Content |
|---|---|
| `main_test.go` | Builds and starts the programs, and looks for secrets in files, output and the list of processes |
| `keeper_test.go` | A run: the keeper, `av-netstack`, `av-proxy`, `av-injector` and the machine |
| `guest_test.go` | The stand-in for the machine |
| `pods_linux_test.go` | The same run in containers, with the real `aviary-keeper` and the real guest. Build tag `podroot` |
| `secret_test.go` | A run with a stored key: the client's `front`, the operator's loop on a fake API server, then the programs of the run |
| `testdata/` | Two files that the one build of `av-injector` in `secret_test.go` takes in place of its own: the server behind it logs digests of what it got, and the values are read without a pod |
| `remote_test.go` | `av-remote`, the helper of the daemon on a Mac, with the test as the daemon |
| `operator_test.go`, `operator_linux_test.go` | A run from nothing but what `go/operator` makes. On a Mac only ports, the address of the core, folders and descriptors are changed |
| `cluster_test.go` | Runs on a real cluster, with the pods of the operator and without the operator. Build tag `cluster` |
| `api_test.go` | The same on a real API server with the operator's loop (`make test-api`, build tag `envtest`) |
| `core_test.go` | `aviary-core` with its keys, its volume and a folder in place of the cluster |

## What is checked

| Test | What it shows |
|---|---|
| `TestARunOfTheOperatorWithASecret` | The host of a key gets it in its header; the program has a placeholder only; the placeholder elsewhere is refused; the value is in no record, object, file or output but the mounted file |
| `TestARunOfTheOperatorWithASealedKey` | The same with a value that the client seals to the injector, under `secrets: sealed`; one for another request or another host is refused; no object and no file ever has it |
| `TestASecretWithoutTheWordOfTheAdministrator` | Without `secrets: allow` the run ends before a pod or a copy is made, and the Secret is not read |
| `TestAProgramRunsAndEnds` | The output and the exit status of a program come through; the helpers end in order; the records have no gap; `aviary-run result` gets the result |
| `TestAHostOnTheListAndOneThatIsNot` | A listed host answers through the three helpers, another is refused, and the log has both |
| `TestTheKeeperIsToldToEnd` | After `SIGTERM` the run is `interrupted`, in the message and in the log, and the program is gone |
| `TestTheKeeperIsKilled` | The helpers end at once, and with them the network. The machine and the program end after 20 seconds, when no keeper came back. `aviary-run verify` finds no end then. The next keeper, the real program with a key of its own, writes it once, and the log is good |
| `TestTheCoreIsKilledDuringARun` | The core gets `SIGKILL` while the program works, and is started again. Each request of the program is in the log once |
| `TestTheHelperOfTheMacFollowsARun` | `av-remote` under its sandbox profile makes a key, follows the run over the death of the core without a hole, and checks the log |
| `TestARunOfTheOperator` | The pods, arguments and Secrets are what [`go/operator`](../operator/README.md) makes. A client with an access asks the core and sees the run `running`, and later its end |
| `TestHostsInARunOfTheOperator` | The hosts of the second test, in such a run. The operator reads the keeper's last message as `completed` |
| `TestTheNextKeeperOfTheOperator` | The keeper is killed. The second keeper as the operator makes it, run by the real program, writes the end once, and the operator reads it |
| `TestTheInjectorTakesTheLoginOfAClone` | The real injector takes the arguments and the login that the operator gives it for a private clone. The clone itself is not tested |
| `TestARunOnAnAPIServer` | `front.Create` with files and `front.Access`; the operator's loop, with its own account, makes the pods; `aviary-run follow` ends with the program's status, and `stop` ends a second run. The kubelet and the machine are stand-ins, and the core reads a copy of what the operator writes |
| `TestASessionOnAnAPIServerOutlivesItsToken` | A run is followed through the proxy of a real API server and the real relay. The token that opened the sessions ends, and they go on both ways. After a break the client comes back with the next token, and no line of the output is lost or doubled. Without its access the session ends. With `AVIARY_TIMING=1` it waits ten minutes for the real end of a token, once a week on GitHub; else it deletes the account |
| `TestADownload` | With `AVIARY_TIMING=1`: how fast 300 MB come through the three helpers, the keeper and the link, and the processor time of each. It judges nothing |
| `TestTheCoreIsKilledInTheMiddle` | The same with 600 records in a quick row from the test itself: none is lost, none is there twice, the log is sealed, and [`go/client`](../client/README.md) finds it good with the fingerprint that `make-keys` printed |

In containers on Linux:

| Test | What it shows |
|---|---|
| `TestPodsRunAProgram` | Output, status, a listed and an unlisted host, asked for with `curl` through the tunnel device |
| `TestPodsOfTheOperator` | The pods of the operator with their users, rights, mounts and modes. Their own probes tell that they started and are ready |
| `TestPodsGiveBackTheChanges` | A file that the program made comes out as a patch, as changed files and as an output, and lies in the core |
| `TestPodsWithoutTheRule` | When the machine reaches the keeper's other port, the run fails and nothing of the program runs |
| `TestPodsWhoseKeeperIsKilled` | The helpers and the program end, and `aviary-guest probe` says so. The program's own user gets no answer from it |

The log of every run is the one that the core gives out, and a client has to find it good first: on a Mac also the program
`aviary-run verify`, with the file that `aviary-core identity` prints. Each test also looks for the private keys of the run
or of the core.

## What is real here, and what is not

In containers all is real but the way out of `av-injector` and the cluster: two network namespaces are the pods, a packet
filter is the network rule, and the arguments and mounts are those of [`deploy/pod`](../../deploy/pod/README.md). On a Mac:

- **Real:** `aviary-core`, `av-netstack` and `av-proxy` as the product builds them; the keeper's code and its file
  `run.json`; the link; every packet.
- **`av-injector` has the build tag `aviary_standin`:** its rules are the real ones, and in place of the internet it
  asks a server inside itself. So no test needs a network, a key or a model.
- **The keeper is this test program in another role.** A Mac has no named sockets that keep frames apart, so
  `aviary-keeper run` cannot reach its helpers there. The role gives them over as descriptors.
- **The machine is a stand-in.** It speaks the real link and has a network stack of its own, but it puts no wall around
  a program. That the program ends with it says nothing about the real guest.
- **A relay of the test stands between `aviary-run` and the core.** The client cannot open a session with the core by itself yet.
  The relay has a key with an access, and changes nothing.
- **The probe is the test.** It reports that nothing was reached, since no rule stands between two processes of one
  machine.

## Depends on / used by

- Uses [`operator`](../operator/README.md), [`kinds`](../kinds/README.md), [`core`](../core/README.md), [`client`](../client/README.md), [`keeper`](../keeper/README.md),
  [`link`](../link/README.md), [`run`](../run/README.md) and [`gateway`](../../gateway/README.md), all from this tree, and
  `gvisor.dev/gvisor` in the version of the gateway.
- Nothing uses it.

## Rules here

- A test uses only folders that it made, and no real Aviary, Keychain or cluster.
- A gap between two parts is named below. It is not bridged here: a bridge would pass where the product fails.

## Tests

```sh
cd go/together && GOWORK=off go test ./...
```

It takes about 40 seconds, most of it the wait after a killed keeper. The form in containers runs in a small VM, after
the tests of the guest:

```sh
guest/linux/internal/pod/podroot/vm.sh <folder of the image>/disk.raw .build/podvm
```

## Not finished

- **The pods of the operator in containers.** `TestPodsOfTheOperator` compiles and has not run yet. It needs the VM.
- **The run in containers has not passed.** Only `TestPodsWithoutTheRule` did. The volumes for the certificate authority in
  `deploy/pod/agent-pod.yaml` answer what stopped the others, and were not tried yet.
- **Files into a run.** The keeper takes them, but no program hands it an upload yet. A clone needs a Git server that the
  stand-in behind `av-injector` is not.
- **A burst of requests just before the end.** The keeper gives a helper 2 seconds for its last records and needs them for its
  own disk. On a busy machine the last ones are missing, and the keeper says so. The tests here make a pause of 50 ms
  between two requests.
- **Who starts the next keeper.** Here it is the test, with what the operator makes. That the operator starts it at the right
  time is tested in [`go/operator/runs`](../operator/runs/README.md).

## On a real cluster

`cluster_test.go` needs `KUBECONFIG` and, in `aviary-system`, the core of the chart with the three kinds, a service `keeper`, the rules of
[`deploy/pod/network-policy.yaml`](../../deploy/pod/README.md) and a pull secret `aviary-registry`. Without `AVIARY_CLUSTER` the tests are skipped.

```sh
export AVIARY_CLUSTER=/path   # core.json, core.fingerprint, base.image, keeper.image
export AVIARY_OUTSIDE=198.51.100.7:443 AVIARY_API=192.0.2.10:6443 AVIARY_NODES=192.0.2.10:10250
cd go/together && GOWORK=off go test -tags cluster -count=1 -v -run TestCluster .
```

`TestClusterRootInAMachine` needs the whole chart instead, with the level `vm` and `root: allow` in its ClusterPolicy, and
`AVIARY_VM_NAMESPACE`: a namespace where you may make a `Run`. Root tries to open the locks of its network and must reach
no node, no API server and no other host. It has not run yet: no cluster with that level was there.

