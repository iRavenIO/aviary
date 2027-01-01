# ADR 0014: several policies for one run

Status: accepted.

## Context

On a Mac one policy holds for a run (ADR 0011). A run on a cluster can have three: the one of the
cluster, the one of the user from the server, and the one of the Mac it was started from. Each may
decide the same key. A policy limits what a run may do, so no policy may open what another one closed.

The [policy contract](../policy-contract.md) says for each key which of two values is the stricter one.
A key of a name or a free text has no such order.

## Decision

The place of the run merges the policies into one and folds with it. `MergeLayers` in `go/policy` does it.
**Between two policies the stricter value holds. What cannot be compared refuses the run.** Nothing is
chosen in silence: a refusal names the key and both sources.

### Which documents take part

1. A layer without a policy takes no part. A layer whose policy could not be read refuses the run.
2. The same bytes twice are one layer.
3. Of two versions of one id, the newer one holds alone. A document that the client sent does not put
   away one that the place has, even with a higher version: then both hold.
4. Two documents with one id, one version and different bytes refuse the run.

### `force`

5. A document that does not name a key has no say about it. The value or the limit of the other document
   holds, also when it is less strict than the built-in value: with one document it would hold too. So
   `security.terminalFilter: false` stays `false` beside a document that is silent, though the built-in
   value is `true`. The built-in value takes part only where a value is compared with "nothing is
   written", and not here.
6. Two values of a key with an order: the stricter one holds. Sizes are compared by their bytes. Of
   three values one must be as strict as each other one.
7. Two lists, where more entries are stricter: all entries. Where fewer are: the common ones, which can
   be none at all. This holds for a list that adds up over the levels too.
8. Two different values without an order refuse the run. So do two values that stand in no chain
   together, such as `open` and `agent-mcp`.
9. `run.env` is merged by variable. Two values of one variable refuse the run.
10. A forced profile stands for the four keys it sets, but for those its own document writes beside it.
    The merged policy names each of them.
11. A document that forces a network rule and one that takes the same rule away with
    `run.network.disable` refuse the run.
12. Lists that together pass a limit of this version, such as 256 blocked addresses, refuse the run.

### `allow`

13. A value is inside when it is inside the limit of every document. For each key, the limit of a
    document is the one the contract gives: the one of exactly that key, else the one with a `*`.
14. Two limits with nothing in common refuse the run. There is no first allowed value to fall back to. An
    empty list of patterns is no such case: it closes the key, and the merged list is empty.
15. Of the first values of two sets, the stricter one leads the merged set, because the first value
    stands in for a refused one.
16. A key forced in one document and limited in another: the forced value must be inside the limit, else
    the run is refused. Taking the nearest allowed value would give one that no document wrote.
17. A document that decides how the agent runs closes `run.agent.args` and the variables of the agent,
    unless it opens arguments itself. This closes them for the other documents too, forced or not.

### `defaults`

18. A preset is no rule, so it refuses no run. The stricter preset holds. One outside the limit of
    any document, its own too, is left out; with no preset left, the first allowed value of the merged
    limit stands in. A preset profile that is left out still brings its keys that are not looser than those
    of the profile in force and inside every limit. Of two without an order, the one of the first layer holds. A warning
    tells the last two.

The caller gives the layers with the strongest first: the cluster, the user, the Mac. The order counts
only for rule 18 and for the order of the entries of a list.

## What was looked at and not taken

- **The strongest layer wins.** A policy of the cluster could then open what the user's company closed.
- **Refuse every difference.** Two companies with 4 and 8 processors would never start a run.
- **For rule 3, the newer version always.** The client sends the policy of the Mac. With the id of the
  cluster's policy and a high version it could put that one away.
- **For rule 16, the nearest allowed value.** It is stricter, but the person who reads either document
  would not find it there.

[ADR 0020](0020-a-conflict-closes-one-key.md) adds an option to rules 8 and 16: close the one key in place of refusing the run.

## Consequences

- The log of a run names every document that took part: `Layers` gives the source, id, version and
  SHA-384 of each. The merged policy has no version and no digest of its own.
- A key without an order can stop every run of a user whose two companies differ. The message names both
  documents, so somebody can change one.
- A new key needs an order in the schemas, or it refuses a difference.
- The Mac merges too: the policy of its server and its own ([ADR 0015](0015-policy-from-the-server.md)).
  `PolicyMerge` in the daemon gives the same answers for the same cases.

The cases are in
[`tests/fixtures/policy-vectors/merge/`](../../tests/fixtures/policy-vectors/merge/README.md), with
answers written by hand from this file.
