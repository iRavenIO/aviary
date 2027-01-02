# ADR 0022: a sealed key for one run

Status: accepted.

## Context

A person wants to give a run on a cluster a key of their own. Today a key comes from a Kubernetes Secret, and who may read that Secret
can read the key. The run API describes another way (`getSealingKey`, `putSecret`): the client seals the value, and only the
run's `av-injector` opens it.

## Decision

1. **`av-injector` makes the key pair**, once, when the keeper asks for it, and before its configuration. It gives out the
   public half. It does this only in the pod of a keeper, never on a Mac.
2. **The keeper asks the core to sign the public half** and hands the statement on. It asks only while the run waits.
3. **The client seals** after it has checked the signature with the pinned keys of the core, the run, the digest of its own
   request and its own name.
4. **The keeper passes the sealed bytes on with the secret as the run asks for it.** The injector computes the binding itself, from the
   id of its run and that secret. So a value opens for one run, one name, one list of hosts, one header and one format.
   A secret for a slot of an agent names none of these. The injector takes them from the agent's definition in its own image,
   so a keeper cannot send such a value to another place.
5. **The injector keeps what it opened the value for.** When its configuration comes, the slot must have the same header and the same
   text before the value. When the rules come, the slot must go to the same host. Anything else ends the run.
6. **A second value replaces the first** while the run waits. After the start the injector takes none and drops its private key.
7. **The run waits for its values for 10 minutes**, as it does for its files. After that it has failed with `not_supplied`.
   This is the limit of the keeper, and a ClusterPolicy does not change it.
8. **A ClusterPolicy names it with a word of its own**: `secrets: sealed` allows sealed values alone, `allow` allows them and
   Kubernetes Secrets, `refuse` stays the default. `allow` asks the administrator for encryption at rest; a sealed value is never
   at rest, so that condition would be wrong for it.
9. **The record of the start names each key**: its name, host, header and variable, and `sealed`. It has no value, no digest of one and no
   length.
10. **A later keeper takes no value.** When a keeper dies, its key pair is gone and the run ends as it does today.

## Who can read the value

| Who | Can they? |
|---|---|
| The program in the machine | No. It has a placeholder |
| The relay, the network and the core | No. They carry sealed bytes |
| Who can read every object of the cluster, or its database | No. No object has the value or the private key |
| The keeper, as it is written | No. It passes sealed bytes on and never has the private key |
| The host that the secret names | Yes. That is its purpose |
| Who can change the images, the pods or the keys of the core | Yes. They can run another injector, or sign another key |
| Root of the node on which the keeper pod stands | Yes. They can read the memory of the injector |

The last two are a limit of the design and not a fault: a key that a machine uses is readable for whoever rules that machine. So
the words for people are "nobody can read it out of the cluster's objects", and not "the administrator cannot read it".

## Security review

- **A keeper that was taken over can have its own key signed**, since the core cannot tell which of the processes of a keeper
  made a key. The injector's key has no proof of its own. Closing this needs an identity for each process of the pod.
- **A changed request.** The digest of the request is in the signed statement, and the secret is in the binding. A changed host, header or
  name does not open.
- **A value sent twice, or for another run.** The key pair is new for each keeper, and the id of the run is in the binding.
- **A wrong value tells nothing.** Every failure to open is the same answer, `secret_unreadable`, without a reason.
- **The value's form is checked before the answer**: printable ASCII and at most the limit of every other key. A line break would
  otherwise split a request.
- **Wiping.** The value is overwritten at the end. The private key is dropped after the start, but the library gives no way to overwrite
  it, so its bytes can stay in the memory of the process until it ends. Core files are off, and the process cannot be read by others.
- **A `Run` made with `kubectl`** has no digest of a request in its statement. A client seals nothing to it.

## Consequences

- An operator of an older version refuses `secrets: sealed`, since it allows only the word `allow`.
- No new event is needed in the record contract: the note `secret` gets the member `sealed`.
