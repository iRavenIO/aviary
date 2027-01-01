# Policy

What a policy forces, defaults or limits, and how it is applied. Part of [`Config`](../README.md).

## What is here

| File | Job |
|---|---|
| `PolicyDocument.swift` | The policy file |
| `PolicyMeaning.swift` | Checks the values of `force`, `defaults` and `allow` when the file is read |
| `PolicyNetworkChecks.swift` | The checks of hosts, rules, the bypass list, countries and the network of an image build |
| `PolicyInForce.swift` | Keeps the last valid policy in force when the file becomes invalid; with none, everything is closed |
| `PolicySource.swift` | Which of the two places of this Mac it was read from, and the reading of the bytes |
| `ServerPolicyJudge.swift` | Takes or refuses a server's document against what was taken before ([ADR 0015](../../../../docs/adr/0015-policy-from-the-server.md)) |
| `ServerPolicyStore.swift` | Keeps that document, and makes one policy of it and the one of this Mac |
| `PolicyMerge.swift` | Makes one policy of several layers, or refuses with the key and both sources ([ADR 0014](../../../../docs/adr/0014-policy-merge.md)). With `closesKeys`, which the daemon does not use, it closes the one key instead ([ADR 0020](../../../../docs/adr/0020-a-conflict-closes-one-key.md)) |
| `PolicyMergeValues.swift` | The merge of `force`, `allow` and `defaults`, key by key |
| `PolicyMergeOrder.swift` | Which of two values of a key is the stricter one, by the key table made from the schemas |
| `PolicyGate.swift` | The policy a change to a run is checked against |
| `PolicyPatterns.swift` | The patterns of a limit |
| `PolicyAgentChannel.swift` | Keeps agent arguments and variables from going around it |
| `ConfigKeyRows.swift` | What the policy says about each key |
| `PolicyPlaces.swift` | Names the forced keys that mean nothing in a place. No program asks for it yet: on a Mac every key has a meaning |

## The server's document

The store keeps `<sha384>.yaml` (the exact bytes) and `state.json` (address, time of the fetch,
last refusal) in the daemon's data folder. The mark in the Keychain says which bytes count.

It writes the bytes, then the mark, then the state. What a crash leaves:

| Crash | What holds | Repaired by |
|---|---|---|
| Before the mark is written | The old document, or nobody signed in as before | The next fetch |
| After the mark, before the state | The new document; the time of the fetch is the old one or missing | The next fetch |
| After the state, before old files are removed | The new document | The next take |

Bytes that are missing or changed, and a mark that cannot be read, stop new runs and builds. A
program that cannot read the Keychain never goes on without the server's policy.

## Depends on / used by

- Uses `Loader`, `Precedence`, `Defaults`, `Document`, `Store`, `YAML`, CryptoKit.
- Used by `Effective`, `Loader`, `Precedence`, `AviaryRuns`, the daemon and the `aviary` command.

## Rules here

- A living run keeps the policy it started with.
- [The policy contract](../../../../docs/policy-contract.md) says what this code answers, for programs
  in other languages. A change here that changes an answer changes the contract and its vectors
  (`make vectors-write`) in the same commit.
- The merge gives the answers of `MergeLayers` in [`go/policy`](../../../../go/policy/README.md). Both
  run the cases of [`policy-vectors/merge/`](../../../../tests/fixtures/policy-vectors/merge/README.md).
- Format: [ADR 0011](../../../../docs/adr/0011-policy-document.md) and [policy
    guide](../../../../docs/policy.md).

## Tests

From the repository root:

```sh
swift test --filter '^AviaryConfigTests\.'
```
