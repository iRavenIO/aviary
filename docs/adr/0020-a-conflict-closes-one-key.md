# ADR 0020: a conflict between policies can close one key

Status: accepted.

## Context

[ADR 0014](0014-policy-merge.md) refuses the run when two policies force values of a key that cannot be compared (rules 8
and 16). With policies for groups a person can be in two groups that disagree on one key. That person then gets no policy at all and can
start nothing, though only one key is in doubt.

## Decision

1. The merge has an option, off by default: `MergeOptions.CloseKeys` in `go/policy`, `closesKeys` in `PolicyMerge` on the
   Mac. Without it every answer of ADR 0014 stays as it is.
2. With it, a conflict over a forced value closes the key: the merged policy forces the strictest value of the key. That is the value
   with which every chain of the key begins. For `run.network.mode` it is `blocked`.
3. The value must be inside the limit of every document. Else the run is refused.
4. The built-in value of a key is never taken for this. For `run.network.mode` it is `open`.
5. A key without such a value still refuses the run: a number, a list, a key without an order, and one whose chains begin
   with different values. So do two limits with nothing in common, and two documents with one id and version.
6. The result names each closed key with the two sources (`Policy.Closed`, `MergedPolicy.closed`), so that a place can say: this is
   closed because two of your groups disagree.

**Who switches it on.** The program that merges the policies of the groups of one person, and that shows the closed keys to that person.
Aviary itself leaves it off, on a cluster and for the pair "file on the Mac and document of the server": there a conflict means
that two places disagree, and somebody should see that at once.

## Consequences

- No document is opened. The merged value is at least as strict as the forced value of each one. A test holds every three values of
  every key with chains against this.
- The policy does not depend on the order of the documents. Which two of three sources are named can.
- The merged value may be one that no document wrote. That is why it is named, and why this is an option.
- A merged policy that is merged again is merged from its documents, so the option has to be given again.

The cases are in `closing` of
[`merge.json`](../../tests/fixtures/policy-vectors/merge/README.md), the same for Go and Swift.
