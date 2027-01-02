# keeper

The program that drives one run on a cluster. It stands in the keeper pod, beside the helpers of the
gateway, and the machine of the run connects to it. The module joins three parts that know nothing of each
other:

| Part | From | Here |
|---|---|---|
| The states of a run and the order of its steps | [`go/run`](../run/README.md) | `keeper.go` gives it the interfaces it asks for |
| The connection to the guest program | [`go/link`](../link/README.md) | `guest.go`, `output.go` |
| The helpers `av-netstack`, `av-proxy`, `av-injector`, and `av-line` in a run with a line | [`gateway/pod`](../../gateway/pod/README.md) | `helpers.go` |

| File | What |
|---|---|
| `keeper.go` | `Config`, `New`, `Drive`; what this keeper refuses |
| `secrets.go` | What the secrets of a request become: given slots, marked network rules and placeholders, or a refusal |
| `agent.go` | The coding agent of a run: its definition, its settings, its sign-in, and how it is started |
| `modelgateway.go` | A run with `run.agent.modelGateway.address`: the key goes to that gateway alone, no provider can be reached, and a reached ceiling ends the run |
| `countries.go` | The blocked countries and addresses, as the ranges of the injector |
| `rules.go` | The network rules of a live run: a person changes them in one step, or not at all |
| `questions.go` | What the program asks for and a person allows or denies |
| `sign.go` | A question of a program for a signature with the SSH key of the person: on the line, and in the log |
| `signinfile.go` | The file with a placeholder for an agent that reads its sign-in from a file |
| `line.go` | The line to the Mac of the person: the key of `av-line`, its connections, and the records about it |
| `standby.go` | What happens while the line is broken: after 30 seconds the program of a run that needs its Mac stands still, and the time of every question waits |
| `livefolder.go` | The live copy of a folder on the Mac: before the program, beside it, and after its end |
| `controls.go` | The mode, the model and the effort of an agent that runs: what Aviary types for a person, and when |
| `policy.go` | The fold of the policies of the cluster and of the client over the request |
| `upload.go` | The files that a client sent: fetched from the core and given to the driver |
| `guards.go` | The exceptions of the cluster, what stays closed for all of them, and the rule about a shared node |
| `guest.go` | The machine: which message and which stream may come in which state |
| `checkpoint.go` | The changes of a run go to the core while its program works ([ADR 0023](../../docs/adr/0023-checkpoints-of-a-cluster-run.md)) |
| `state.go` | The saved state of an agent's run: kept at its end, and put into the machine of a run that goes on |
| `machine_files.go` | `machineFiles`: an upload, a clone, the base and the parts of the result, for one machine |
| `output.go` | The output of the program, kept up to a limit |
| `helpers.go` | Start and end of the helpers, their records, and the valve that packets pass |
| `isolation.go` | The level `vm`: the guest's kernel held against the kernels of the nodes, and whether root is asked |
| `walls.go` | The proof that the cluster's network rule holds, and the canary: a port only that rule closes, on which the machine and the probe wait until their rule is there. The keeper looks at it before the start only |
| `probe.go` | The reports of the probe pod: how they are sent, and which one counts |
| `settings.go` | The settings of a run that this keeper knows |
| `exec.go` | A program or a shell that somebody runs beside the run's own, with its records |
| `calls.go` | The calls of the run API that need the living machine, from the core alone: stop, extend, prompt and environment, execs and signals |
| `stream.go`, `live.go`, `websocket.go` | The stream of a program for clients, what is kept of its output, and the WebSocket under it |
| `store.go` | What the run, the helpers and the guest report, until it is safe; when the log is in danger |
| `events.go` | The form of these records, as the Mac writes them |
| `spool.go` | The records that the core does not have yet, on the keeper's disk |
| `sender.go` | Gives the records and the files to the core, in order, and learns from it when the run must stop |
| `successor.go` | A keeper that comes after a lost one: it starts nothing, fetches the files and writes the end of the run |
| `file.go` | The file that tells the keeper its run |
| [`files/`](files/README.md) | Asks the guest for files in and out, a clone, the base and the result |
| [`tunnel/`](tunnel/README.md) | Carries the packets between the machine's tunnel stream and `av-netstack` |
| [`cmd/aviary-keeper`](cmd/aviary-keeper/README.md) | The program |

The pods are in [`deploy/pod`](../../deploy/pod/README.md).

## The order

1. Connect to the helpers. Get the certificate of `av-proxy`.
2. Take the machine's connection. Send it the certificate, and the addresses it must not reach.
3. Go on only if the machine reached none of them, the probe has reported the same with its own key, and nobody came
   to the keeper's listeners. The operator has confirmed each address in the last ten minutes. The machine's own
   node may answer; the record then says that wall 3 does not cover it.
4. Give the helpers their rules and write the start marker. Then the files: an upload, or a clone, which uses the
   network under two rules of its own that go away after it. Then the base for the changes. Then the program.
5. At the end: the program, then the helpers with their last records, then the result and the end marker,
   then the machine.

## Rules

- **A lost part ends the run.** A helper that dies, a record that a helper may not send, a guest that breaks the
  protocol, a listener that is gone or that somebody reached, a probe that misses two reports: no packet passes
  from then on, and the program is stopped. A wall that fell is an `alert` in the log.
- **No root where wall 3 has a hole.** When the machine's own node answers, or nobody knows, `GrantRoot` refuses with
  that reason: root could undo the pod's own filter, which alone closes that way.
- **Output over its limit cuts the result, not the run.** The run goes on with its network, and the record says how
  many bytes were kept.
- **The end is always told.** A disk that hangs makes the log not whole, and the end does not wait for it. A log is not
  whole either when the alert of a wall or the last records of a helper are missing.
- **Closing the way out waits for nobody.** Not for a packet that `av-netstack` does not take, and not for a helper.
- **No record, no network.** When a record cannot be kept or takes longer than 250 ms, the run is cut off: packets stop, and the helpers
  refuse new requests. Connections that are already open in `av-proxy` cannot send anything more to the
  machine, but they are not closed yet.
- **The helpers get their stop from the outside in** (injector, proxy, netstack). A helper that sees its neighbour
  go before its own stop reports a fault.
- **A program goes on without its keeper for 20 seconds**, or for `resume_seconds` of the run's file (at most 600), and
  without a network. Then the guest ends it: SIGTERM, 10 seconds, SIGKILL.
- **A record is safe when it is on the keeper's disk**, and leaves it when the core has confirmed it. When the oldest one
  waits for 60 seconds, the spool is full, or the core says so, the run is cut off until that is over.
- **Only the core calls.** It opens the connection, proves itself with its seal keys and says who the caller is
  (`Aviary-Actor`) and under which id it answers (`Aviary-Request-Id`). Whoever cannot prove it is not answered. The core
  checks the access; the keeper writes the actor into the log before it acts, and refuses every call but `stop` when the
  program is over.
- **A client never holds a program up.** The keeper keeps the last 256 KiB of each output, for ten minutes after the end.
  What is older is named as a gap.
- **Files never take the room of the log.** `volume_bytes` in the file is the size of the keeper's volume. An upload, what
  it unpacks to and the result get what the log and the output leave of it when they are full. Without the size, or
  without room, the keeper does not begin.
- **The end takes as long as the core goes on**, at most `KeeperGrace` of `go/run` less a reserve. That is the grace period of
  the pod. A core that takes nothing for two minutes ends the wait.
- **Nothing stands after the end marker**, and what the machine or the probe does at its end is no fall of a wall.
- **A cut closes what is open.** The helpers get the mode `blocked`, which ends also the connections that nobody reads.
- **A later keeper starts no program.** The run whose keeper died ends as `keeper_lost`. The guest has ended the program
  with the link and waits for ten minutes. The later keeper has the same key for the link and another one for the core
  (`core.certificate` in the file). It waits two minutes for the machine, lets it stop what is left, and fetches the
  changes and outputs that were asked for. What it does not get is named in the end of the run. What only the last
  keeper had, such as the output of the program, is lost, and the core says so.
- **A clone gets two rules, only while it runs:** `GET …/info/refs` and `POST …/git-upload-pack` of the one repository.
  For a private one the injector adds the login, from the file `files.git` of its `--given` folder. The keeper and the
  machine never have it, and the injector wipes it when the rules go. The program
  starts only after the injector has said so.
- **The core has the last word.** When it refuses the keeper for good (`restored`, `gone`, `old-keeper`), the run ends.
- **What only the guest said is marked**: `fromGuest` names the attributes, or the record has the trust `guest`.
- **What the keeper cannot do is refused by name** (`not_offered`), before anything starts. A setting is never
  dropped in silence.
- **Every request about files has a new id and a limit of time:** `Limits.Start` for the inputs, for a clone at most 30
  minutes, `Limits.Collect` for the result. A machine that says nothing does not hold the run.
- **A clone brings the commit that was asked for, or the run fails.** Another one ends the link.
- **A checkpoint stops nothing.** It ends before the result is taken, and one that fails is a line in the log.
- **A part of the result counts only when all of it was checked.** It is written once, while it comes; a part that breaks
  off is thrown away. A part that fails takes no other with it. An
  output that is not there is named as missing by its reason, not by its path.
- **Nothing of the environment or of a secret is logged.**
- **The files of a client** come from the core. The keeper asks for them until they are there, for 10 minutes, and the
  driver holds size and digest against the request once more. The record of the files has the sender as its actor. After
  the start marker the core is told to take the upload away.
- **The policy of the cluster and of the client are folded** by [`go/policy`](../policy/README.md): the stricter value
  holds, a document that cannot be read stops the run, and a key that this place cannot carry out is refused.
- **No exception, whatever a document says:** the API server, the nodes, the core, the keeper itself, link-local and
  metadata addresses, and `run.network.blockAddresses`. Without the address of the core a run with an exception stops.
- **Below the level `vm`** the machine and its keeper are on one node only when `shared_node` says so.

## The level `vm`

Before the machine gets anything, its hello names the release and boot id of its kernel. The run fails when either is
missing or is that of a node. This stops a cluster that gives an ordinary container where a VM was asked for. It does not
stop an image that was made to deceive: a guest that lies can only be the image of the run itself. It also does not
prove that the other kernel is a hardware VM.

Root is given at the start only, and only when the file says `root`, the level is `vm` and the cluster's rule covers the
machine's own node. Root can undo the tunnel and the pod's filter, so the keeper relies on neither then: the proof from
outside (its listeners and the probe pod) stays.

## Use

```go
k, err := keeper.New(config)
if err != nil {
	return err
}
defer k.Close()
r, err := k.Drive(ctx) // r is the run at its end; err says what is missing in its log
```

## Test

```
cd go/keeper && GOWORK=off go test -race ./...
```

The guest is a stand-in that speaks the real link. Most tests have stand-ins for the helpers too.
`real_test.go` builds the real helpers from `gateway/` and gives them open descriptors, as the Mac app does. The
named sockets and the system call filter of a pod need Linux and are not tested here.

## The files of an agent

Claude Code gets the files that a run on a Mac gets too, in `/etc/claude-code`: the managed settings, the guide and the
subagents (`agentfiles.go`). They belong to root, so neither the agent nor a project can change them. They hold:

| Setting | What the file says |
|---|---|
| `run.agent.hookSet` | The hooks of the set. The sets are in the folder `hook-sets` beside that of `--agents` |
| `run.agent.subagents` | The subagents and the skill. On by default, as on a Mac |
| `run.agent.mcp.allow` | The only MCP servers that load |
| A policy that forces `run.agent.skipPermissions` to false, or does not allow true | The agent cannot turn its questions off |
| A policy that forces or limits `run.agent.model` | The model, and the models to which the agent may change |

`run.agent.fold` is no file: the proxy folds the requests. The agent's hook reports its permission mode, and each change
becomes a record, 64 at most. The program could forge such a report, so nothing is decided by it.

**Codex has no such file.** `hookSet`, `subagents`, `mcp.allow` and `fold` are refused for it. It starts with its questions
when a policy asks for that, but its own settings can turn them off. A record with the note `agent-open` says so. What a
policy says about the network, the secrets, the time and the number of calls holds for Codex too, since none of it is in the
box.

## The saved state

At the end of an agent's run the keeper sends one archive to the core: `state.json` (agent, version, session), `home/` with
the folders that the definition names in `persist`, and `files/` with the workspace, `.git` included. A run with
`resumes` gets both folders back before it starts, and its agent the session with `resumeArgs`.

- **Nothing that can hold a sign-in is kept.** Files such as `auth.json` in the agent's folders are left out by their name. The session files are
  searched for what looks like a key, without the placeholders of the run. A find, and the whole state is dropped.
  The workspace is not searched: it goes back to the same person, as the result does.
- **When there is none, the log says why:** a lost machine, a keeper that was told to end, no room, or a find. The run itself ends as it would have.
- **The core decides who goes on.** It gives a keeper only the state of the run that its own run names, when one person created both and the
  first has ended. Every other case gets one and the same answer.
- A state of a newer version of the agent, or of another agent, is refused.
- The changes of a run that goes on are those since the state, and not since the first run.

## Not finished

- An agent starts from the definition in the folder of `--agents`. A sign-in that is on a Mac is refused. An agent does not
  start as root. `run.context.sift` and the skills and plugins of a library are not carried out.
- A secret comes from a Kubernetes Secret or sealed from the client ([ADR 0022](../../docs/adr/0022-a-sealed-key-for-one-run.md)). The
  gateway gets the slot and the marked rules, the program a placeholder, and the keeper never has the value. Sealed values were
  tried with the real programs on one machine and, with a made-up key, on a cluster. A run with a private clone from the
  host of a secret is refused.
- **The notes of a result have no place yet:** the files that the machine left out of the changes or the outputs, with
  the reason (a socket, a name that is not text). They are dropped. The result of a run needs a member for them.
- The record of an upload or a clone has no `list` of the files, since a record of a run cannot hold a blob yet.
- The bodies of requests and answers are not sent to the core: no policy asks for them yet.
- Of the calls of the run API these are refused as `not_offered`: single files. Of the settings only
  the network mode and the two lists of hosts change in a live run. Questions are asked for hosts only: not for SSH, for root
  or for what a program asks with `aviary-request`. An exec has no other user than the program.
  `GET /runs/{id}/terminal` is the terminal of the run's own program when `interaction` is `terminal`. Otherwise it gives the
  output and takes no input.
  It can be asked for from before the program starts until the run is over. Who asks before the start is written into
  the log right before the program starts, and not at all for a run whose program never starts.
- On a real cluster runs of the level `container` have gone through since 26 December 2026. The level `vm` has not.
