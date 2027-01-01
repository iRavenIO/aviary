# ADR 0019: ask before a key is used

Status: accepted.

## Context

ADR 0017 lets a run use a key of the person without seeing it. An agent that was misled could still use the key for
its own ends. The person must know when that begins, without being asked at each request.

## Decision

1. `av-injector` holds the first request that carries the placeholder of a key and asks. Requests for the same key and
   host wait for the same question. Nothing leaves before the answer.
2. The answer "for this session" comes first. A question for each request would be answered without reading.
3. "Always for this project" is a row in Aviary's database with the key, the project and the host. The gateway gets
   the hosts that still need a question when the run starts. Replacing or removing the key deletes its rows.
4. A policy that forbids the kind `key`, or the answer `project`, makes these rows count for nothing.
5. After the answer the gateway reads the key again, so a key that was replaced meanwhile is never sent in its old form.
6. Whatever fails on the way is a no: no answer, no window, a lost message, the end of the run.
7. The question holds no query of the address, since a query can hold a value.
8. The record names the first use of a key for each server, not every use. Each request is in the exchange records
   already.
9. A credential without a variable, which a rule of the configuration names, is not asked about: the person wrote the
   rule for it, and runs with nobody there depend on it.

## Consequences

- A tool with a short time limit may give up while the question is open. Its next try works once the person has said
  yes for the session.
- A run with nobody there uses a key only when it was always allowed for the project.
- The policy that asks each time does so by `access.answers`, which holds for every kind of request.
