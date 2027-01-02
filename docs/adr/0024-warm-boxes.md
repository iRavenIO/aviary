# ADR 0024: warm boxes

Status: proposed. It is built only after the stages of a start were measured on a cluster (decision 9).

## Context

A start of a run on a cluster goes through a namespace, the rules of the network, two pods, their images, the kernel of the
machine at the level `vm`, and the proof of the walls. Only then does the work arrive. Most of this does not depend on who asks.

Kubernetes moves no object from one namespace into another, and the identity of a run is its `Run`. So a box that waits cannot
become a `Run`. It can only be taken by one.

## Decision

1. **A warm box is the machine alone.** A new object `WarmBox`, in a namespace for a pool, has an image, a level and a size. The
   operator makes a namespace for it with the rules of the network and the pod of the machine. The guest program runs in it, and
   no program.
2. **A warm box has no keeper, no gateway and no probe.** These carry the id, the rules and the keys of a run, so they are made
   for the run, as today. Without a keeper there is no way into the box for anybody, also not for the account of the pool. There
   is no session that would have to be closed at the join, and none that could be forgotten.
3. **The guest waits for one keeper.** The operator makes the key of the first keeper together with the box, in a Secret that only it
   reads, and gives the box the pin and the address of a Service that nobody stands behind. The guest tries that address as it
   does today when a keeper is late. The key is used for the run that takes the box, or it goes with the box.
4. **The claim is two writes.** The account of the pool writes the namespace and the name of one `Run` into the box. The field can be
   written once. The `Run` names the box with its namespace, name and uid. The operator joins them when the box names exactly this
   `Run`, the image, the level and the size are the same, and the box is ready. Otherwise the run starts cold and the box stays as it is.
5. **The box is taken first, then the run says so.** The operator writes the uid of the `Run` into the status of the box, on the
   condition that nobody was there before and that the box did not change since it was read. Then it writes `joined` into the
   status of the `Run`. After a crash in between it finds its own uid and goes on. `cold` or `joined` is written before any pod of
   the run is started and never changes.
6. **After the join nothing is special any more.** The run has the namespace of the box. Its keeper proves the walls before the
   program starts, as for every run: that the machine reaches the keeper and nothing else, and at the level `vm` that its
   kernel is its own. What was true when the box was made counts for nothing. The creator of the `Run` is its only creator.
7. **A box is used once.** A box that was claimed is never given back. It is destroyed when its run ends, when its `Run` did not
   appear within ten minutes of the claim, and when nobody claimed it within an hour.
8. **A box counts.** It takes a place in the most runs of the installation and of the namespace of the pool, and its size counts
   against the quota there.
9. **First the gain is measured.** The log of a run says how long each stage of its start took. When the machine takes less than half
   of the time of a start on the cluster of the first user, this is not built.

## Review of the walls

| What could go wrong | What prevents it |
|---|---|
| The box of one person is used for another | Nothing of a person is in it before the join, and after the join it belongs to one `Run` until both are gone |
| Two runs take one box | One conditional write into the status of the box. The second finds a uid that is not its own and starts cold |
| The account of the pool looks into the box | There is no keeper to talk to. The account has no right in the namespace of the box, as nobody has one in that of a run, and admission refuses ephemeral containers there |
| The account of the pool gives its box to a run of its own choice | It gets nothing by it: the `Run` is made by somebody with the right for it, and admission looks at that one |
| Somebody else makes the `Run` with the name in the claim | It has to be a person who may make runs in that namespace. It gets an empty machine |
| The box waits, and the node or its rules change | The keeper proves the walls after the join, and the operator asks again whether the node may carry this level |
| The program of the image starts while the box waits | The pod starts the guest program and nothing of the image, as for every run |
| The key of the first keeper is read while the box waits | It lies in the same kind of Secret as that of every run, only longer. It opens an empty box, and only to somebody who can also stand behind the Service |
| The box is used to hold resources | Decision 7 ends it after an hour, and decision 8 counts it |

## What a warm box never holds

A folder, a prompt or an environment; a key or its placeholder; a token, a name or an id of a person; a rule that lets a host
through; a policy of a run; anything of an earlier run. The form of the object has no field for any of them.

## How it is tested

- 100 claims at once on 10 boxes: 10 are joined, and no box has two runs.
- A run that names a box of another `Run`, one that was not claimed, one of another image or one that is not ready starts cold.
- The operator ends between its two writes and comes back: the same box, once.
- A claim without a `Run`, and a box without a claim, are destroyed after their time.
- A box whose network rules were opened while it waited does not start a program.

## Alternatives

- **A whole run that waits, with keeper and gateway.** It saves more time. But the keeper has the id of the run in its keys, its
  log and its gateway, and all of them would have to be changed while they live. What is changed can be changed wrongly.
- **Images on every node in advance.** It needs nothing of this and takes away the largest part when an image is new to a node.
  The chart can do it today with a DaemonSet of the administrator. It comes first, and the measurement is made with it.
