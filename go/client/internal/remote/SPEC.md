# The protocol of av-remote

Version 1. `av-remote` is the client of the [run API](../../../../api/run/v1/README.md) for the daemon on a Mac. One helper
serves one place. The daemon starts it, gives it one end of a stream socket, and speaks first after `hello`. The frames that
both sides are held against are in [`tests/fixtures/remote-vectors`](../../../../tests/fixtures/remote-vectors/README.md).

## 1. Start

```text
av-remote --socket-fd 3 --folder /real/path/of/its/own/folder
```

- Nothing secret is in the arguments or the environment. The place, the access key, the token and every secret come in messages.
- The folder is empty, belongs to the daemon's user alone and has a real path. It is for what is too large for a message.
- The standard error gets one line of JSON at the start and one at the end, with no name of a run or a place.
- The helper ends when the daemon closes the socket (status 0), after `SIGTERM` (0), after a fault in the form of a message (1),
  or when it cannot start (2). No run ends with it.

## 2. Frames

A frame is the length of the message (4 bytes, big-endian, 1 to 1,048,576) and the message, one JSON object in UTF-8:

```json
{"version": 1, "type": "get", "id": 7, "body": {"run": "run_01HZ0000000000000000000000"}}
```

All four members are there. Bytes are base64 with padding. A name counts in its exact case; a name twice, one that is not
listed here, or text after the object is a fault. A fault in the envelope or in a message of section 5 ends the connection.
A fault in the body of a request gets the error `bad_request`.

**The daemon always reads.** What it does not want yet it leaves with the helper by the limits of section 4.

## 3. Requests

The daemon gives each request an `id`, higher than any before. It gets one `answer` or one `error` with that `id`, and for
`follow` and `attach` other messages before. Requests run beside each other, and 64 are open at most. `open` has to be answered
before anything but `new-key` is sent.

| Type | Body | Body of the answer |
|---|---|---|
| `new-key` | `{}` | `key`: the text to keep in the Keychain and to give to `open`. `public_key`: for the `RunAccess` |
| `open` | `place`, `key`, `token` | `{}`. Once. It connects to nothing yet |
| `token` | `token`: a renewed one | `{}`. Later calls use it |
| `create` | `request`: the body of `createRun`. `key`: the idempotency key, 16 to 128 characters | `run`, `request_digest` |
| `input` | `run`, `name`, and either `data` or `file` | `{}` when the place has all of it |
| `secrets` | `run`, `request_digest` from `create`, `secrets`: `name`, `use` as in the request, `value` | `{}` when the place has all of them |
| `get`, `stop`, `result` | `run` | The answer of the API |
| `list` | `limit`, `after`, `states` | The answer of the API |
| `follow` | `run`, `after`: the last record that the daemon has, or 0; `head`: the hash of that record | `record`: the last one of the run. `verified`: see 4.1 |
| `attach` | `run`, `exec` (`main` is the run's program), `stdout_position`, `stderr_position` | `exit`: `ExecEnd` of the API |
| `signal` | `run`, `exec`, `signal` | The answer of the API |
| `change-settings` | `run`, `settings`: each key with its whole new value | The answer of the API |
| `control` | `run`, `control`, `value` | The answer of the API |
| `access-requests` | `run` | The answer of the API |
| `answer-access` | `run`, `request`, `answer` | The answer of the API |
| `fetch` | `run`, `part`, `file`, and `bytes` and `digest` as `result` named them, at most 2 GiB | `bytes`, `digest`. Anything else than exactly these bytes is an error, and no file is left |
| `export` | `run`, `file`, `force` | `bytes`, `digest` |
| `verify` | `run`, and `file` for a log that was exported before | `good`, `deleted`, `records`, `sealed_through`, `faults`, `warnings`, `losses` |
| `remove` | `run`, `reason` | The answer of the API |
| `renew` | `run`, of a cluster | `{}` |
| `new-line` | What the run may ask this Mac for, at least one: `sign_with` (the public half of an SSH key), `model` (`agent`, `slot`, `choice`), `folder` (`dir`, `state`, `exclude`) | `line`: the member of the request. `kept`: for the Keychain, with the private key of the line |
| `line` | `kept`, `run`, `request_digest`, and for `model` the folder `resources` of the app | `{}`, only when the line ends. See 4.3 |
| `choose` | `folder`, `take` (`mac` or `run`), `paths`; without one all that waits | `{}` |
| `undo-folder` | `folder` | `kept`: what stays since the person changed it later, 200 names at most |
| `pack` | `dir`, a copy of a project that the daemon made, and `file` to write | `bytes`, `digest`, and `left`: what is not in the archive, and why, 200 names at most |
| `take-changes` | `dir`, the same copy, and `file` with the part `changes` of a run | `{}`. After an error the copy is good for nothing |

- **`place`** has `server` or `relay`, `fingerprint`, `identity`, and if needed `ca` and `created_by`. `ca` and `identity` are texts
  and not paths. The meaning is that of the file of a place in [`aviary-run`](../../cmd/aviary-run/README.md). `fingerprint` and
  `identity` are always needed. With `key` the helper has a session with a core itself.
- **A cluster reached directly** also has `api` and `namespace`. `relay` lies under `api`, and `key` is needed. Then `create` writes
  the `Run` and a `RunAccess` for the key with the token of the person, and answers when the operator gave the run its id (at most
  90 seconds). `stop` of a run that has not begun is done there too. The access holds for a day; `renew` gives the next one.
- **`file`** is one name in the folder: letters, digits, `.`, `-` and `_`, no dot first. A file to write must not be there. An input
  above about 700,000 bytes needs a file. An environment has at most 262,144 bytes and never goes into a file, since it can hold
  secrets.
- **A secret is sealed in the helper**, only to a key that the pinned core signed for this run and this request, and only when
  `created_by` is the name in that signature. The daemon keeps `request_digest`, so that a new helper can go on.
- **`good`** is the word to show. It is false for a log that was deleted, for one without its end, and for another core's.
- **`signal`, `control`, `change-settings`, `answer-access` and `remove` are sent once.** After a lost answer the error is `no_connection` and nobody knows whether it was done.
  `create` with the same key, `input`, `secrets` and `stop` can be sent again, and so can `change-settings` and `answer-access` with the
  same values.

An `error` has `code`, `message`, `passing`, and from the place also `status` and `details`. `passing` says that a later try may go
better. Codes that are not the API's: `bad_request`, `too_many_requests`, `cancelled`, `no_connection`, `answer_too_large`,
`typed_too_much`, `too_many_streams`, `log_not_good`, and `failed` for the rest. Show `message` as text: a part of it can come from the place.

**Text of the place that nobody cleaned.** It can have control characters and can be written to mislead. Show it as text and never
give it to a terminal, except `output`: `message` and `details` of `error`; `message` of `waiting`; `data` of `event` and `output`;
all of `attached`; `run` of `create`; `exit` of `attach`; the whole answers of `get`, `stop`, `result`, `list`, `signal`, `change-settings`,
`control`, `access-requests`, `answer-access` and `remove`;
`warnings` and the names in `losses` of `verify`.

**What the pin covers.** With `key` the session itself ends at the pinned core, so everything that comes is from it. Prefer the key.
With `token` alone there is only TLS to a server. The pin then covers the key that secrets are sealed to, and the records and seals
of `follow` and `verify`. It does not cover a `state`, the output of a program, what is typed, inputs, the answers of the API or a
result whose digest came from the same server: whoever holds the server can read and change these.

## 4. Streams

### 4.1 `follow`

| From the helper | Body |
|---|---|
| `event` | `number`: 1, 2, 3 and so on in this request. `kind`: `record`, `seal` or `state`. `data`: the bytes as the core has them. `record`: the number of a record. `verified`, with a seal: every record up to this number is proved |
| `waiting` | The connection is gone or refused: `code`, `message`, and `again_in_ms` until the next try |

Records come in order, each once, without a hole. After a break the helper asks again from the last seal, so that no
seal is missed, checks what comes twice against what came before, and gives only what is new, as long as the error is a passing one. A `state` comes again after each connection, so it also ends a `waiting`.

**What is proved.** The helper holds each record against the hash of the one before it, and each seal against the pinned keys and
the record that it names. A record above the last `verified` is not proved yet: show it so. The answer names both numbers once
more. A record or a seal that is not good ends the request with `log_not_good`, which no other try makes better. Give `head`
with an `after` above 0; without it nobody holds the first record against the one that the daemon has. Whether the log has its end and
what the installation log says is only in `verify`.

### 4.2 `attach`

| From the helper | Body |
|---|---|
| `attached` | `AttachedFrame` of the API, for each connection |
| `output` | `stream` (1 or 2), `position`, `data` |
| `gap` | `stream`, `from`, `to`: these bytes are gone |
| `accepted` | `bytes`: how much of what was typed in this request the program took |
| `unsure` | `bytes`, `end`, `reason`: this much of what was typed, and with `end` the end of the input, was not accepted. Nobody can tell whether it arrives. `break`: the line broke. `no_input`: the program takes none |
| `waiting` | As above |

After a break the output goes on at its position. **Nothing is typed again**, and no size is sent again: a relay can hold the first
bytes and deliver them later, whatever the place shows. Everything that was typed before the new `attached` and not accepted is
in `unsure`, which comes before it. The person decides. After `attached` send the size again. A position that moved in between
can end the request with an error of the place; then `attach` again.

### 4.3 `line`

The line of a run to this Mac ([ADR 0025](../../../../docs/adr/0025-the-mac-line.md)). The helper checks what the run asks, holds each
call of the model against the rules, and keeps the folder the same. It has no SSH agent, no Keychain and no person: it asks the
daemon. Each line has a helper of its own, since the sandbox opens one folder for one run.

| From the helper | Body | The daemon's `reply` |
|---|---|---|
| `line` | `up` | |
| `ask-host` | `question`, `host`, `key` | `known`: `same`, `other`, `elsewhere` or `unknown`. Anything else counts as `other`, and nothing is signed |
| `ask-sign` | `question`, `key`, `git`, `user`, `host`, `host_key`, `host_checked`, `host_elsewhere`, `once_only` | `answer`: `deny`, `once` or `session`. Anything else is no answer |
| `ask-agent` | `question`, `message`: one message for the SSH agent | `data`: what it said |
| `ask-sign-in` | `question` | `token` and `account`, or `over` when the sign-in ran out |
| `question-over` | `question` | None. Nobody needs the answer any more: take the dialog away |
| `model-call` | `method`, `path`, `status`, and `why` when it was refused | |
| `folder` | The state of the live copy. Of each list the first 200 names, and `waiting` and `stays` count all | |

A `reply` has the `id` of the request and the `question`. `failed` says that the daemon has no answer. The daemon signs only with the key
of the line, and only after it showed the question of that signature.

### 4.4 Limits

Every `event`, `output` and `gap` counts with its data and 256 bytes until the daemon has taken it. At 1 MiB of a `follow` and
1.5 MiB of an `attach` the helper reads no more from this stream, and a place may send 1 MiB of each output beyond what was taken.
A `gap` allows nothing by itself: take it with `position` at its `to`. Take both outputs, since they share the limit. A place that
takes nothing of what is typed for 30 seconds loses the connection. None of this holds up another request. `follow`, `attach` and what moves a file or a log each have a connection of their own.

A core takes 16 connections with one key. So 10 `follow` and `attach` together can be open; the next one gets `too_many_streams`
at once. With them 2 more requests can move a file or a log, and one `export` or `verify` is done at a time; the next one gets
`too_many_requests`. When the core still refuses a
connection, since something else uses the key, the daemon hears `waiting`.

At most 262,144 typed bytes can wait, also while the place is away; more ends the request with `typed_too_much`.

## 5. Messages about an open request

They have the `id` of the request and get no answer. One about a request that has just ended is ignored.

| Type | Body | For |
|---|---|---|
| `taken` | `event`: every event up to this number is stored | `follow` |
| `taken` | `stream`, `position`: the output up to here is taken | `attach` |
| `type` | `data` | `attach` |
| `type-end` | `{}`: no more input. A terminal needs the byte 0x04 in its place | `attach` |
| `resize` | `columns`, `rows`, each 1 to 1000. The last one counts | `attach` |
| `cancel` | `{}`. The request ends with the error `cancelled`, and its program goes on | every request |
