# ADR 0025: the Mac line

Status: accepted, not built yet.

## Context

An SSH key, the sign-in of an agent and, if the person wants it, the project folder stay on the Mac. A run on a cluster needs
them there. The Mac opens no port, and what lies between the two must learn nothing and change nothing.

## Decision

1. **The ends.** On the Mac a process of the person who made the run. In the cluster `av-line`, a program of its own in the
   keeper pod, with its own user. It holds no key of the person and has no way to the network. It talks to the keeper and to the two
   programs that need a channel, each over a socket of its own.
2. **The way.** The Mac opens its usual session with the keeper, through the relay that the client uses already. In it the call
   `GET /runs/{id}/line` becomes a WebSocket, since the core carries nothing else, and the keeper hands its bytes to `av-line`. Inside this stream runs the line: a
   second TLS 1.3 session with the hybrid group, from the Mac to `av-line`. The keeper, the relay and the API server carry its bytes.
3. **It is a link.** The line uses [`go/link`](../../go/link/README.md): two pinned keys, streams with a class and a window, and going on
   after a break of up to one minute. Nothing new is invented for the wire. `av-line` takes, and the Mac dials.
4. **What each end proves.** The client makes a key for this one run and puts its pin into `createRun`, in `line.pin`. So it stands in
   the digest of the request. `av-line` makes its key in its memory. The core signs the public half together with the one for secrets, in the
   same statement, with the use `line`. The Mac checks that statement as it does before it seals a secret
   ([ADR 0022](0022-a-sealed-key-for-one-run.md)): the signature, the run, the digest of its own request, its own name. Both ends check
   before the first byte of a message.
5. **Channels have a fixed meaning.** `sign`, `model` and `files`. The request names those that it allows, in `line.channels`, and the record of
   the start names them too. `av-line` opens no other, and the Mac refuses one that it did not allow. No message has an address that
   the Mac would dial: for `model` the Mac takes the host from the definition of the agent, for `files` the folder from its own
   start, for `sign` the key from its own choice.
6. **What comes from a run is hostile input.** The Mac reads each message strictly and with a limit before it holds it:

   | Channel | One message | Open at a time | Started in a minute |
   |---|---|---|---|
   | `sign` | 64 KiB | 4 | 30 |
   | `model` | the head 64 KiB, the body 32 MiB, in pieces | 16 | 240 |
   | `files` | the head 64 KiB, in pieces | 4 | 600 |

   What is over a limit is refused and not queued. `av-line` holds the same limits, so a flood ends at the run that made it.
7. **After a break.** Within a minute the link goes on and nothing is sent twice. After that the Mac makes a new link with the same two keys,
   with pauses from one second up to one minute. A request that had no answer then has failed for `av-line`. Only the channel says whether
   it is asked again: `files` yes, as reading and comparing change nothing; `sign` yes, as a question with a new number, and an old answer fits
   no new question; `model` never by the line, since a call costs money. The agent decides that itself.
8. **One line for a run.** A new link takes the place of the old one only when that one is broken. A client can end the line for good; after that
   this run takes none any more.
9. **The keeper knows only whether the line stands.** `av-line` tells it `up` or `down`, and the run shows it. Standby
   builds on that: after 30 seconds without the line the guest stops every process of a run whose calls or files need the Mac, and
   lets them go on when it stands. The pods and the memory stay, and the time limit runs on. A run that asks only for signatures is
   not stopped: only the program that asked waits. The time of a question never runs while the line is broken.
10. **A keeper that is new has new keys.** The line of a run does not outlive its keeper, as the run itself does not.

## What an attacker can do

| Who | Can | Cannot |
|---|---|---|
| The relay, the network, the API server | Hold the bytes back or cut them. See when and how much is sent | Read, change, repeat or reorder: the inner session notices it and ends |
| The keeper, taken over | The same. It can also say that the line is up when it is not | Read a channel. But it can have a key of its own signed (see below) |
| The box | Ask as much as the limits allow for what the request allowed. Each use of an SSH key asks the person | Reach `av-line` other than through the gateway's programs, name a host, a folder or a key |
| `av-line`, taken over | Ask for what the box may ask. Read what goes over the channels | Get the SSH key or the sign-in: both stay on the Mac. Give one answer to another question |
| Another run, or another person in the cluster | Nothing: the keeper takes the call only from who made the run, and the pin does not fit | Use this line |
| A process on the Mac of the same user | What that user can do | |

**The limit from ADR 0022 holds here too:** the core cannot tell which process of a keeper made a key. A keeper that was taken over can
have its own key signed, stand in the place of `av-line` and read the channels. It still does not get the SSH key or the sign-in. Who rules the
cluster's images, pods or the keys of the core can do the same. So the words for people are: the key stays on the Mac, and who rules
the cluster can ask it for what the run was allowed.

## What was not chosen

- **A tunnel, or an SSH connection with a forwarded agent.** It would carry any address, and the far end would rule what is asked.
- **The session between client and keeper alone.** The keeper would see all content.
- **A port on the Mac, or a service between the two that we run.** The first opens the Mac, the second is one more who could read.
- **The form of the messages with the relay in it.** [Gleipnir](https://github.com/iRavenIO/gleipnir) or another way can carry the same bytes later.

## Consequences

- The run API gets `line` in `createRun`, the call `POST /runs/{run_id}/line`, and the use `line` in the signed statement.
- A place without `av-line` says so under `features`, and a request with `line` is refused there as `not_offered`.
- The Mac needs a process that lives as long as the line: `aviary-run line <run>` at first, and the app later.
- The security review stands at the end of [issue 94](https://github.com/iRavenIO/aviary/issues/94), before the merge.
