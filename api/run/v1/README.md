# The run API, v1

One OpenAPI file for a run on a cluster: create it, give it files and secrets, work with it, take its result
and its log. It is a preview, marked `v1alpha1`. No server serves every call yet.

## What is here

| File | Content |
|---|---|
| [`openapi.yaml`](openapi.yaml) | 30 calls: who serves each, the role it needs, its errors, its limits and the record it leaves. The states of a run and their moves. The answers on security are in its first description |
| [`streams.md`](streams.md) | The two streams that OpenAPI cannot describe, frame by frame |
| [`examples/`](examples/README.md) | A `command` run and an agent run, call by call |
| [`check.py`](check.py) | Checks all of this |

## How to read it

A run goes `preparing`, `waiting`, `starting`, `running`, `ending`, and ends as `completed`, `failed` or
`interrupted`. `cut_off` stands beside `running`: the log cannot be written, so the program is cut off
from everything. `x-aviary-run-moves` has every move and its cause.

| Member of a call | Says |
|---|---|
| `x-aviary-served-by` | `front`, `keeper` or `core` |
| `x-aviary-role` | The role it needs. Today a caller has `use` (view, control and answer) and `delete` |
| `x-aviary-errors` | Its errors beside the common ones. The table of all codes is `x-aviary-error-codes` |
| `x-aviary-records` | What it leaves in the log, in the words of the [record contract](../../../docs/record-contract.md) |
| `x-aviary-limits` | Its limits. `limits.*` are numbers that `getPlace` gives |

## On a cluster reached directly

The Kubernetes API's proxy does not tell the far end who calls. So a part of the calls is made on
Kubernetes objects, and the client library hides the difference.

| Call | Is |
|---|---|
| `createRun` | Creating a `Run`, whose name is made from the idempotency key, and a `RunAccess` for the client's key. The object already exists: the client compares the request and reports the same run or `idempotency_conflict` |
| `getRun`, `listRuns` | Reading `Run` objects. After an object is gone, the core answers `getRun` |
| `getPlace` | Reading the status of the `ClusterPolicy` |
| `stopRun`, `extendRun` | In the session, by the keeper. Before there is a keeper, `stopRun` is deleting the `Run` |
| All others | In the session: TLS 1.3 with a hybrid group, both ends prove a key, through the relay to the core. The core hands the calls of the keeper on to it |

## The check

```sh
python3 api/run/v1/check.py
python3 api/run/v1/check.py --self-test
```

It needs PyYAML and jsonschema 4 in that Python and downloads nothing. `--openapi-schema FILE` also holds the file against the official
OpenAPI 3.1 schema, when there is a copy of it on the machine.

It checks: every `$ref`; every schema; that each call has the members above; that errors, states and moves
agree with each other; every example against its schema, its parameters and its errors; that sizes, digests,
positions, hashes and links in the examples are true; the bytes of the example in `streams.md`; that no
example holds something in the form of a known key.

It does not check:

- that a server or a client does what the file says. The types, states and errors of
  [`go/run`](../../../go/run/README.md) are compared by a test there;
- the rules that stand in words: what a caller may see, that a repeat starts nothing, what is recorded;
- values of `settings` and the policy document, which have their own schemas in `schemas/`;
- `format` and `contentEncoding`, which JSON Schema only notes;
- the frames beyond the one example, and the HPKE and signature forms, which need code and vectors.

## Decisions, and why

| # | Decision | Reason |
|---|---|---|
| 1 | The file is here and not in `go/run` | It is a contract for every language. A Go module cannot embed a file from outside itself, so `go/run` carries a copy that a test compares with this one |
| 2 | There is no "start" call. A run starts when the last declared piece is there | One call less to forget, and nothing starts with a part missing |
| 3 | The five minutes of waiting count from `waiting`, not from the create. `preparing` has 10 minutes of its own | A slow image must not use up the client's time |
| 4 | A run that ended for want of its inputs loses its machine at once, but its key and its object stay for 24 hours | If they went after five minutes, a late repeat of the create would start a second run |
| 5 | A policy that forbids a run shows as `failed` with `failure`, not only as an answer to the create | The keeper folds the policy, and it does not exist yet when the run is created |
| 6 | `stopRun` and `extendRun` are carried out by the keeper | The front could not do it: a `Run`'s request cannot be changed, the keeper checks live changes, and the record needs the caller as actor |
| 7 | `extendRun` names the whole new limit | A repeat adds nothing. The record holds the same number |
| 8 | An event is shown only after the core stored it, and its position is its `seq` | One numbering, live and afterwards, and nothing is seen that is not in the log. So the core serves both event calls, not the keeper |
| 9 | Prompt and environment are uploaded with a random `nonce` | Their digests are in clear in the `Run`. Without it a short text could be guessed |
| 10 | Uploads go in parts with a position; files moved in a live run go whole | The first can be gigabytes over a poor line. The second are small and must appear in one step |
| 11 | Run ids have capitals, as in the log | The record contract fixes this form. Odin's ids are in small letters. A Kubernetes name cannot have capitals, so the object has a name of its own |
| 12 | A role is `create`, `view`, `control`, `answer` or `delete` for each call, though only `use` and `delete` are given today | Finer roles then need no change here |
| 13 | `session` with an agent ends when the agent exits; with a command it goes on | The first is what a Mac does today. The second is what a harness needs that only uses execs |
| 14 | Changes of rules in a live run go through `changeSettings`, with keys of the policy only | A cluster needs live rules too. Rules beyond the policy's keys stay "not offered" |
| 15 | The answer `project` to an access request is not there | A cluster has no project file to write it to |
| 16 | A stream that falls behind gets a `gap`; the program never waits for a client | A client that vanished must not be able to stop a program |
| 17 | Removing is a `POST` with a reason, not a `DELETE` | A `DELETE` has no dependable body, and a reason in an address ends up in logs |
| 18 | The header is `aviary-request-id`, not Odin's name | The engine needs no Odin |
| 19 | Too many runs is a refusal (`limit_reached`), not a queue | There is a ceiling and no queue. A queue that nobody asked for would hide the limit |

## Open points

- `storage.keepRunsDays` has a meaning only on a Mac, so on a cluster the number is the place's own (`limits.result_days`).
- No policy key says how long a cluster run may be idle: `vm.standbyIdleSeconds` is for a Mac. The number is
  in the request and the place.
- `run.changes.push` is no key yet. A pushed branch is "not offered".
- The record contract has no record for a secret that arrived, for `cut_off`, or for who removed a run and why.

## Open questions about the transport

1. Does a WebSocket inside the session pass the cluster's proxy and the relay in both directions, for hours?
   If not, what carries the frames of `streams.md`?
2. Does the proxy cut a stream that is quiet, and is a ping every 60 seconds enough?
3. Can the admission part set the run id, and make the object's name from the idempotency key safe when two
   people in one namespace use the same key?
4. How does the relay refuse others without knowing who calls? (Which keeper a run has is no question of the client
   any more: the core knows it and hands the call on.)
5. How does deleting a `Run` before there is a keeper give the record its actor?
6. Does the limited right that a person has allow reading the status of the `ClusterPolicy`, for `getPlace`?
7. May a `Run` hold a policy document of 1 MiB beside the rest? The API server has a limit of its own.
8. When an access is over in the middle of a stream, does the stream end at once? This file says that it does.

If a trial on a cluster fails and the API becomes an aggregated API of the cluster, the calls stay and the table "On a
cluster reached directly" goes.

## Rules here

- One code has one status and one meaning. A new error goes into both lists.
- A new call names its role, errors, records and limits, and has an example. The check insists.
- A wish that a place cannot fulfil is refused by name, never dropped.
- What the program wrote is marked `x-aviary-text: program`.
