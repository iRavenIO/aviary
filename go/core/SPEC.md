# The wire between a keeper and the core, version 1

This text is enough to write another end. One core serves the keepers of all runs. A keeper sends what it
recorded, and the core confirms a thing only when its disk has it. The Go code is in [`intake/`](intake/README.md),
the statement of section 7 in [`runkey/`](runkey/README.md). The records themselves follow
[the record contract](../../docs/record-contract.md).

## 1. Connection and names

- HTTP/1.1 over TLS 1.3 with the group `SecP384r1MLKEM1024` only, ALPN `http/1.1`, no resumption and no early
  data. The keeper dials.
- Both ends show exactly one certificate that they made themselves, with a key on P-384. No authority is asked, and no
  name in a certificate counts. What counts is the **pin** of the key: `sha384:` and the hex of the SHA-384 of its
  SubjectPublicKeyInfo.
- **The core knows a keeper** by its pin. The operator writes it beside the run and the number (`run.json`, members `id`,
  `keeper`, `keeper_key`). The core asks with every request, since a connection can live longer than a keeper.
- **A keeper knows the core** by the fingerprint of the core's seal keys. Its first request on each connection
  is `GET /proof`. The answer is `{"identity", "statement"}`: the identity of the core, and a statement with
  `schema` = `aviary-run-key/v1`, signed by both seal keys, that names the key of this very connection with `use` = `core`.
  Before that has been checked, a keeper sends nothing.
- The core takes the run and the number from the pin and from nowhere else. No path and no body names a run. So a
  keeper reaches its own run only.
- One key has at most 16 connections at one time, counted from the handshake. A connection without a request for a
  minute is closed.
- **The number.** Whoever makes keepers (the operator) gives the first one of a run the number 1 and each next one
  the next number. A number is never given twice. The core refuses a number below the highest one that said
  hello (`old-keeper`).

## 2. Form of the messages

- A body is one JSON object under the strict reading rules of section 2 of the record contract (no `null`, no
  name twice, whole numbers up to 2^53). A member that this text does not name is refused.
- Files and bodies are bytes, sent in chunks. A connection that breaks before the last chunk gave nothing.
- Times are microseconds since 1970 in UTC.
- A refusal has a status of 400 or more and the body `{"code", "message", "position"}`. The keeper goes by the
  code:

| Code | Meaning | What the keeper does |
|---|---|---|
| `unavailable`, `busy` | The core cannot do it now | Tries again, with a pause that grows |
| `hello` | The core does not know this keeper yet, or not any more | Says hello |
| `gap` | The batch begins behind `position` + 1 | Goes on at `position` + 1 |
| `old-keeper` | A higher number took over | Cuts the run off and ends itself |
| `other-spool` | Another spool spoke under this number | The same |
| `start-expired` | The run asked for no start after a time that is over, and it never started. It never will | The same |
| `start-unknown` | The run must not start, and its work may have run already | The same |
| `restored` | The core lost what it had confirmed | The same. The run cannot go on |
| `gone` | The run was deleted | The same |
| `refused` | The item at `position` + 1 cannot be recorded | A fault of the keeper: cuts the run off |
| `cut` | The run is cut off and this cannot be stored | Cuts the run off |
| `not-found` | There is no such file | |
| `malformed` | A fault of the keeper | Cuts the run off |

A break without an answer leaves open what the core did. The keeper says hello and goes on.

## 3. `POST /v1/hello`

First on each new start of the keeper and after each break.

```json
{"acknowledged":41,"spool":"6f1d9e4b6a100192f0c47b3a7c1e8a52"}
```

- `spool` is the name of the keeper's spool: 32 hex digits by chance, made with the spool and kept in it. The first
  hello of a number binds it to the spool. A keeper that lost its spool would count from 1 again, and new items
  would look like old ones; so a new spool needs a new number.
- **The first hello of the first keeper is the start.** The keeper starts the program only after the answer. When the request
  of the run has `start_before` or `start_once`, the core decides here, by its own clock, and has it on the disk before it
  answers:
  - The time `start_before` is over, and no keeper of the run ever had a yes: `start-expired`. That stays so for this run,
    also when the clock goes back.
  - A run of the same creator had the same `start_once` before: `start-unknown`, also after `start_before`. The core keeps a
    number for 30 days from the start, or from `start_before` when that is later, also when the records of the run are
    removed. It is kept as a MAC.
  - The core lost something after the run was made, because its volume was restored or is empty: `start-unknown`.
- `acknowledged` is the newest position that the core confirmed to this keeper. When the core has less, it lost
  confirmed records, and answers `restored`.

```json
{"cut":"quota","position":41,"quota":10737418240,"sender":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","state":"live","used":10737418240}
```

- `position` is the newest one that the core has from this keeper. `state` is `new` (no start marker), `live` or
  `ended`. For an ended run `end_state` is `completed`, `failed` or `interrupted`, and `end_reason` the reason of the
  end marker, absent when it has none. `cut` is absent when the run is not cut off.
- The first hello for a run makes the run. The first hello of a higher number takes the run over. When an older
  keeper had spoken, the core writes a `loss` with `what` = `batch` itself: nobody knows what was only in that
  keeper's spool. The new keeper does not write this loss again.
- A number above 1 for a run of which the core has no keeper gets such a loss too, before the start marker: there was a
  keeper before, and nothing of it is here.
- When the core's database has no such run, it looks into the logs of its older senders (after a restore). It answers
  `restored` when one of them has the run, and `gone` when one has its tombstone.

## 4. `POST /v1/items`

```json
{"first":42,"items":[{"type":"heartbeat"}],"spool":"6f1d9e4b6a100192f0c47b3a7c1e8a52"}
```

- At most 2,097,152 bytes and 1,000 items. Items have the positions `first`, `first` + 1 and so on. The first item of
  a spool has the position 1, and no position is left out.
- **The acknowledgement** is `{"position": 42}`, with `cut` when the run is cut off. Everything up to `position` is on
  the core's disk, and the keeper may forget it. The core may take a part of a batch and then refuse; `position`
  in the refusal counts as well.
- **An item sent twice** is recognised by its position and confirmed again. It is not compared with the first one.
- One request with items at a time for each run. A second one waits, and holds no other run. The core writes a batch in
  steps, and between two steps the other runs get their turn.
- **At most 8 items of a batch are no events, and at most 4 of them heartbeats.** A batch with more is `malformed`.
- **Heartbeats come at the interval of the start marker.** The core takes 4 at once and then at most 4 for each
  interval; the answer to more is `busy`, and `position` counts what stood before. A heartbeat says that the run lives
  now, so a keeper puts no new one into its spool while an older one is not confirmed.

The items. Each becomes exactly one record, but for an `interrupt` without a loss.

| `type` | Members |
|---|---|
| `event` | `kind`, `origin`, `trust`, `outcome`, `summary`, `ts`; optional `end_ts`, `tool_use_id`, `actor`, `attrs`, `blobs`, `parent` |
| `start` | `heartbeat` (seconds), `actor`; optional `policy` (`id`, `version`, `source`, `sha384`) or `no_policy` = `true` |
| `heartbeat` | None. Sent at the interval of the start marker |
| `end` | `state`; optional `reason`, `actor`, `summary`. `reason` is `exited`, `paused`, `stopped`, `time_limit`, `idle`, `keeper_lost`, `not_supplied`, `not_started` or `machine_lost`; another one is `malformed`. With `failed` both or none of `failure`, a code of the run API, and `failure_text`, at most 2048 bytes |
| `interrupt` | Optional `loss`. Closes a run whose end nobody saw: it gets no end marker |
| `loss` | `loss` (`what`, `count`, `from`, `to`, `reason`). `to` = 0: until now |

- The core gives a record its sender, run, `seq`, link and `event_id`. The markers have the time of the core's
  clock; an event keeps its own `ts`.
- `actor` has the members of section 5 of the contract: `kind`, `id`, `vouched_by`, `voucher_id`.
- `attrs` is a **text** that holds a JSON object. It may break the strict rules, as what a program sends can; the core
  then moves it to a blob, as section 4.2 of the contract says.
- `blobs` is an array of `{"part", "sha256"}`. The core adds the SHA-384, or the fault `missing` when it does not have
  the body.
- `parent` is the position of an earlier item of this keeper. The core writes `parent_seq`. A position that it
  does not know is left out.
- An `event` has happened already. When it cannot be recorded, the core writes a `loss` in its place and goes on. An
  event that does not fit into a request is a `loss` that the keeper writes.
- The core seals the run and its installation log with every fifth heartbeat and at the end.

## 5. Bodies and files

| Request | Does |
|---|---|
| `PUT /v1/bodies/<sha256>` | Keeps the body of an event. The core computes the digest and refuses another content. A body that is there already is confirmed again. Sent **before** the event that names it |
| `PUT /v1/files/<kind>?name=<name>` | `kind` is `result` or `state`. Takes the place of the file with that name as a whole, or not at all. Answers `{"kind", "name", "sha384", "size"}` |
| `GET /v1/files/upload?name=<name>&sha384=<hex>&size=<bytes>` | What a client sent into the run. The three are what the request of the run declares; another file under the name is `not-found`. The bytes, with the digest in the header. The reader checks size and digest. The header `Aviary-Actor` says who sent it, for the keeper's record `file` |
| `DELETE /v1/files/upload` with the same three | The machine has the upload, so the core takes it away. `refused` before the start marker, because the client may still ask how much is there. Sent again it is confirmed again |
| `GET /v1/files/state?name=state` | The state named `state` of the run that the run of this keeper goes on from (`resumes`), when one person created both and the first has ended. Otherwise `not-found`, always with the same words. The bytes, with the digest in the header `Aviary-SHA384`. The reader checks it at the end |
| `GET /v1/files` | `{"files": [...]}`, every file of the run but the bodies |

- A name is 1 to 1024 bytes of UTF-8 without control characters. It is a name and never a path: the core puts it into
  no path. A run has at most 4096 files, and their names together fit into one answer; one more is `refused`.
- **A checkpoint** is a `result` with the name `checkpoint/` and a time as `2027-01-02T03:04:05.678Z`. The next one takes its place,
  whatever its time, and so does a result with the name `changes`. It has at most 256 MiB, and after it half of the quota is
  free, or it is `refused`. It never cuts a run off.
- **A state** that has no room in the quota is `refused` and cuts nothing off. 4 MiB stay free for the last records.
- **A loss with `fromTs` 0** reaches back to the newest record of the run.
- **A result and a state are in the log before they are confirmed.** The core writes a record of the kind `file` itself, with
  `path` (the name), `bytes`, `digest` and `via` = `result` or `state`. The keeper writes no record for them. So they come
  after the start marker, and before it they are `refused`. A file sent again with the same content gets no second
  record.
- **The time of files.** An upload goes when the run has ended. A result and a state go so many days after the end
  (`--result-days`, 30 unless set), which the core counts down while it runs, so a clock that jumps ends nothing. For the time
  between two starts at most a day counts. No file goes while its run lives or while somebody reads one of the run, for which he has 6 hours, and
  each time the installation log gets an entry `content-expired` first. Bodies stay with the records.
- **An upload comes to the core and not to the keeper**, so a keeper that starts again finds it. The core takes the parts from
  the client (`putInput` of [`api/run/v1`](../../api/run/v1/README.md) for `files`), encrypts them as they come, and enters the
  file only when size and digest are those that the request declares. Until then nobody can fetch it: the keeper gets
  `not-found` and asks again. An upload that is not finished is thrown away after 5 minutes without a part and when the core
  ends. A prompt, an environment and a sealed secret go through the core to the keeper and are kept nowhere in it.
- **After each hello the keeper asks for `GET /v1/files`** and compares name, size and SHA-384 with what it sent. It sends
  again what is not there or is another one: a core that was restored can miss a file.

## 6. When a run is cut off

`cut` in an answer to a hello or to items says that the keeper has to cut the run off now: it stops the frames both
ways, closes the open connections, the terminal and every `exec`. It then sends what its
spool still holds, since that has happened.

| `cut` | Why | Until |
|---|---|---|
| `quota` | The run reached its quota: records, seals and entries by their bytes; a body or a file rounded up to 4096 bytes, and 1024 for its row | Somebody raises the quota. The next answer has no `cut` |
| `full` | The core's disk has no room but its reserve | There is room again |

While it is so, a body and a file are refused with `cut`, and with a full disk the hello of a new run too. Items are taken, up to 64 MiB above the quota; after that
they are refused with `cut` too.

## 7. `POST /v1/keys`

The core signs public keys of the run, so that a client can seal a secret to it and know the keeper it speaks to.

```json
{"keys":[{"alg":"mlkem1024-p384","public":"<base64>","use":"secret"}],"seconds":3600}
```

| `use` | `alg` | `public` |
|---|---|---|
| `secret` | `mlkem1024-p384` | The public key of HPKE with MLKEM1024-P384, 1665 bytes |
| `session` | `ecdsa-p384` | X and Y, 96 bytes |

One key for each use, and at most a day (86,400 seconds). The answer is the signed statement: canonical JSON with
`schema` = `aviary-run-key/v2`, `device_id`, `run_id`, `keeper` (the number), `ts`, `expires`, `keys`, `request_digest`, `created_by`, and
`signatures` as in a seal. The signatures cover `aviary-run-key/v2`, a line feed and the canonical bytes without `signatures`, by
ML-DSA-87 and by ECDSA P-384.

**A client** has the fingerprint of the core's keys from the configuration of the place. It gets the identity of the
core (`{"device_id", "keys": [{"alg", "public_key"}], "schema": "aviary-core-identity/v1"}`) over any way, for example as a file from `aviary-core identity` (without `device_id`, since a restore changes it), computes the
fingerprint and refuses another one. Then it checks both signatures, the run, the end, `request_digest`, `created_by`, and that the
number is not below one it saw before. The fingerprint is `sha384:` and the hex of the plain SHA-384 of the canonical text
`{"ecdsa-p384-sha384": <key id>, "ml-dsa-87": <key id>, "schema": "aviary-core-keys/v1"}`.

**`request_digest`** is `sha384:` and the hex of the SHA-384 of the exact bytes of the body with which `createRun` made
the run. The client computes it from what it sent, and never takes it from an answer. Without it a relay in between
could give a client the id of another run with that run's true keys, and the client would seal its secret to that run.
A run that was made as an object, without `createRun`, has no such member, and a client seals nothing to it. A statement of
`aviary-run-key/v1` about a run is refused: only the key of the core's own connection is signed so.

**`created_by`** is who created the run: the name that the admission rule of the place stamped on the `Run`
(`spec.createdBy`), character by character. The client compares it with the name that it has at the place, from its own
configuration or from the API server, and never from an answer of the relay. So somebody who copies the request into a run
of his own does not get the secret: his run has his name. It is the name and not the digest of a client's key, since a
`RunAccess` with a key is made only after its run, and in a run nobody has proven a key that he merely names. Both members
are there, or neither.

The digest reaches the core in this way, and the core keeps it from the first hello of the run on:

1. Whoever serves `createRun` computes it from the bytes and writes it into the `Run` as `spec.requestDigest`. The
   admission rule stamps `spec.createdBy` with the caller of that very request, and lets nobody change the spec. The same idempotency key with other bytes gets `idempotency_conflict`.
2. The operator copies it into `run.json` as `request_digest`. A text that is no digest counts as none.

The relay is not on this way: it may write neither a `Run` nor a ConfigMap of the system's namespace.

## 8. Who may enter, and since when a place is trusted

The core reads three things in its own namespace, and has no right on anything else of the cluster:

| Object | What the core takes from it |
|---|---|
| ConfigMap `run-<uid>`, `run.json` | `run`, the run in the form `Run` of [`api/run/v1`](../../api/run/v1/README.md), at most 1 MiB, which the core shows and keeps; `id`, `created_by`, `created_at`, `request_digest`, `start_before`, `start_once`, `keeper`, `keeper_key`, `keeper_address` (`host:port` where the keeper takes live calls), `files` (`{"bytes", "digest"}` when the request declares an upload); for each entry of `access`: `name`, `public_key`, `role`, `created_by`, `created_at`, `expires_at` |
| ConfigMap `place` | `trusted_since` (RFC 3339) and `readers.json`, the names that may read every run |
| `RunAccess` with `endedRun` | An access to a run whose object is gone |

- **Trust none.** A `place` or a `trusted_since` that is missing, empty or no time never means "no limit". No new run begins
  (`unavailable`), and nobody enters. The keepers of runs that began before go on, or their records would get a hole.
- **A run or an access that was made before `trusted_since` is refused.** So is one without `created_at`: nobody can say that it
  was made later.
- An access gives what its role says and no more: `use` or `delete`, for its one run, until its end, a day at most.
- An access with `endedRun` counts only when the run has no object any more. With the role `use`, its maker also has to be
  the creator of the run, whom the core has kept, or one of the readers.
- A key stands in a run for whoever named it first. So nobody can put the key of another into an access of his own and
  give him his name, or shut him out.
- Two runs with one id, or two keepers with one key: neither counts.
- **What cannot be read is not gone.** While a `run.json` cannot be read, or `place` does not say since when it is trusted, a key that no other run names gets `unavailable` and
  never `old-keeper`, and no access to an ended run counts, since that run may live. The same holds for the keys of two runs
  that say the same.
- **A run that is gone is ended in the log** after 5 minutes, when its object is away or the operator calls it over, and no
  keeper wrote meanwhile. When the place lists no run at all and more than one has no end, it takes an hour: a place looks
  like that when it was emptied by mistake. When it lists runs again, the 5 minutes begin anew for each that is missing.
- **A run that never began is closed on the word of its keeper**, which the place passes on: `keeper_end` in `run.json`
  with `log_whole` true, and the end `not_started`, `not_supplied` or `stopped`. The core keeps the run even when no keeper
  spoke to it, and after the 5 minutes refuses every keeper of it and writes its end marker, which names the core. A log
  that has the start is not closed so. Without that word the run gets its loss and no end marker.
- The core counts what one person may do at a time by the name of the account. A server that makes accesses for many people under
  one account counts as one person. How such a server says for whom it asks is open.
- The core asks with every request. What it knows is at most 10 seconds old, so a key that was taken away enters for that
  long. When the API server gives no answer, the last picture holds for a minute. After that nobody enters. One read at a
  time is on its way, and after 2 seconds the questions go on without it.

## 9. The live calls: from the core to the keeper

A client has a session with the core alone. The core hands the calls of the keeper on, one connection for each call:

1. The core connects to `keeper_address`. TLS 1.3 as in section 1, the core being the client. The certificate of the keeper must
   have the pin `keeper_key`; with another one the core says nothing and the client hears `unavailable`.
2. The core proves itself first: 4 bytes with a length, then its signed statement. Only then does the keeper read a request.
   [`session.FromCore`](session/README.md) is a listener that does this.
3. HTTP/1.1 follows. Method, path, query and body are those of the client. Of his headers only `Accept`, `Content-Type`,
   `Idempotency-Key` and those of a WebSocket go on.

| Header | What |
|---|---|
| `Aviary-Actor` | Who calls: JSON of the schema `Actor`, in ASCII. The core has checked him and his role. A header of this name from a client is thrown away |
| `Aviary-Request-Id` | The id under which the client gets the answer. An error of the keeper has it as `request_id` |

- **The core looks at the access every 15 seconds while the call lasts**, and cuts the connection when it is over or when the run
  has another keeper. A stream then ends without a frame `error`; attaching again says why.
- The core writes nothing of what passes, neither to its volume nor to its log.
- A keeper has 2 minutes to begin its answer. It redirects nobody.

## 10. What this does not give

- A keeper can lie about its run. The core records what it says.
- Whoever can write ConfigMaps in the core's namespace can speak for every run.
- The mark has a MAC with a key that comes from the key of the store. So whoever may only write ConfigMaps cannot make a
  mark. He can still put an **older** mark back; with a volume of the same time the core notices nothing.
- Two that share one account of the cluster are one creator. Whoever works with the relay and may also create runs under
  the name of the client gets its secret.
- An older statement about keys stays good until its end. So an end is kept near.
