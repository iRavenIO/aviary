# The record contract

This file fixes the bytes of an Aviary log: the record, its hash, the chain, the seal, the
installation log and the export file. A program in any language that follows it can write a log the
others accept, and check a log the others wrote. Two programs must agree on it: the
daemon on the Mac (Swift) and the module `go/record` (Go), which the cluster edition uses.

What the events mean to a reader (turns, tool calls, tokens) is in
[trace-contract.md](trace-contract.md). Why the format is what it is: ADR 0010
([adr/0010-local-log-record-format.md](adr/0010-local-log-record-format.md)). Where this file and another document
differ, this file holds; section 14 lists the differences.

**Version 1.1** (January 2027). New since 1.0: a record of a service (section 4.6), the origin `runtime` (section 4.1),
the entry `results-removed` (section 9), and a file of a run whose first records are gone (sections 10 and 11).
Every log of 1.0 keeps its bytes and its answer.

**Status.** The Mac follows all of this file, except what is marked **cluster only**: those records are
written by the cluster edition, which is a preview, and the Mac does not write them.

## Contents

1. [Terms and rules of reading](#1-terms-and-rules-of-reading)
2. [Canonical JSON](#2-canonical-json)
3. [Hash and chain](#3-hash-and-chain)
4. [The event record](#4-the-event-record)
5. [The actor](#5-the-actor)
6. [Loss, markers and notes of the host](#6-loss-markers-and-notes-of-the-host)
7. [New events: exec, shells, files, control](#7-new-events-exec-shells-files-control)
8. [The seal](#8-the-seal)
9. [The installation log](#9-the-installation-log)
10. [The export file](#10-the-export-file)
11. [What a verifier checks](#11-what-a-verifier-checks)
12. [The neutral envelope](#12-the-neutral-envelope)
13. [What an attacker can and cannot do unseen](#13-what-an-attacker-can-and-cannot-do-unseen)
14. [Where this file and another document differ](#14-where-this-file-and-another-document-differ)
15. [The tests, and the way out after a restore](#15-the-tests-and-the-way-out-after-a-restore)
16. [The vectors](#16-the-vectors)

## 1. Terms and rules of reading

| Term | Meaning |
|---|---|
| Record | One event of a run, as canonical JSON bytes. The bytes are the record; database columns are copies |
| Run | One chain of records with one `run_id` |
| Sender | The one writer of a log: a Mac's daemon, or a cluster's core. Named by `device_id` |
| Host | The part outside the program's machine: the daemon on a Mac, the keeper on a cluster |
| Hash | `sha384:` and 96 lower-case hex digits |
| Head | The hash of the last record of a chain |
| Verifier | A program that checks a log and reports faults |

"Must" binds both languages. Times are whole microseconds since 1 January 1970 UTC, from the host's
clock. Nothing in a log proves that this clock was right.

File references are hints: the code moves, and a line number can be off by some lines. Short names stand
for these files:

| Short name | File |
|---|---|
| `CanonicalEvent` | `shared/AviaryKit/Sources/AviaryKit/CanonicalEvent.swift` |
| `CanonicalJSON` | `shared/AviaryKit/Sources/AviaryKit/CanonicalJSON.swift` |
| `Strict` | `shared/AviaryKit/Sources/AviaryKit/CanonicalJSONStrict.swift` |
| `Verifier` | `shared/AviaryKit/Sources/AviaryKit/LogVerifier.swift` |
| `Seal` | `shared/AviaryKit/Sources/AviaryKit/Seal.swift` |
| `Event` | `shared/AviaryKit/Sources/AviaryKit/Models/Event.swift` |
| `LossEvent` | `shared/AviaryKit/Sources/AviaryKit/Models/LossEvent.swift` |
| `EventChain` | `daemon/aviaryd/Storage/EventChain.swift` |
| `Seals` | `daemon/aviaryd/Storage/Seals.swift` |
| `InstallLog` | `daemon/aviaryd/Storage/InstallLog.swift` |
| `Sink` | `daemon/aviaryd/Gateway/RecordSink.swift` |
| `Parts` | `daemon/aviaryd/Runs/LiveRunParts.swift` (functions are named, its lines move) |
| `Export` | `cli/aviary/Run/LogExportFile.swift` |

## 2. Canonical JSON

The form is RFC 8785 with the extra rules below. It is used for event records, seals and
the bodies of the installation log.

| Subject | Rule | Where |
|---|---|---|
| Encoding | UTF-8, no byte order mark, no white space, no line feed at the end | `CanonicalJSON:60-64`, fixtures |
| Order of members | By the UTF-16 code units of the names, at every level. This is not byte order for characters above U+FFFF | `CanonicalJSON:123` |
| Escapes in strings | `\"` `\\` `\b` `\t` `\n` `\f` `\r`; every other character below U+0020 as `\u00` and two lower-case hex digits. Nothing else is escaped: not `/`, `<`, `>`, `&`, U+007F, U+2028 or U+2029 | `CanonicalJSON:140-160` |
| Unicode | Characters are written as they are. No normalisation. A lone surrogate cannot be written | `CanonicalJSON:156` |
| Whole numbers | Digits only, `-` in front of a negative one, no `+`, no leading zero. `-0` is written `0` | `CanonicalJSON:167-182` |
| Other numbers | The shortest digits that give the same 64-bit float, laid out as ECMAScript does: `2.5`, `0.000001`, `1e-7`, `5e-324` | `CanonicalJSON:167-193` |
| Largest whole number | 2^53 (9007199254740992) is accepted, 2^53 + 1 is not. RFC 7493 stops at 2^53 - 1; Aviary allows one more | `Strict:9`, `:35`, `:244` |
| Not a number, infinity | Refused | `Strict:34` |
| `null` | Never written. An absent value has no member. `null` in an array is refused | `Strict:29-30`, `CanonicalEvent:220-238` |
| Empty object, empty array, empty string | Written as they are: `{}`, `[]`, `""` | `CanonicalJSON:113-133` |

**Reading.** A reader takes one JSON value under these rules and refuses anything else:

- The grammar of RFC 8259, white space allowed between tokens, nothing after the value but white
  space (`Strict:51-59`).
- A name that appears twice in one object, at any level, is refused (`Strict:114`). The same name
  written once plainly and once with an escape counts as twice.
- `null`, a whole number above 2^53 in size (also when written as `1e16`), invalid UTF-8 inside a
  string, an unescaped control character, a lone surrogate and an unknown escape are refused.
- A number written with digits only is judged by its digits. A number with a point or an exponent is
  judged after rounding to a 64-bit float (`Strict:246`). So `9007199254740993` is refused, and
  `9007199254740993.0` and `9007199254740992.5` are accepted, as 2^53.
- A whole number in another form is the same value: `3.0` is 3. `3.5` is not a whole number.
- A value nested deeper than 64 levels, and an event record of more than 32,768
  bytes, are refused. The outer object is level 1. Honest records stay far below both. Without
  the limit a deep value could end the reader.
- Member names are ASCII. A writer writes no other name and a reader refuses one.
  Reason: Swift compares strings by Unicode equivalence, so it takes `é` in one and in two code
  points as the same name; Go does not. All names a writer uses are ASCII.
- Two texts are equal when their UTF-8 bytes are equal. This holds for every
  comparison in this file: ids, hashes, schema names, names of members.
- U+FEFF inside a string is a character like any other, also as the first one, and is
  kept.

**Canonical form is demanded of a seal, not of a record.** A seal that is valid JSON in another form
is refused (`Seal:254`). For an event record the verifier hashes the stored bytes and never writes
them again, so it does not test the form. The reason is that a later change in a
writer must never make an honest old log look changed. A writer must always write the canonical form.

For Go: the package `encoding/json` (version 1) lets the last of two equal names win, replaces
invalid UTF-8 and lone surrogates, matches struct fields without regard to case, and escapes `<`,
`>`, `&`, U+2028 and U+2029 when it writes. It must not read or write these bytes. `bufio.ScanLines`
takes away a `0x0D` before the line end, and a `bufio.Scanner` stops at 64 KB a line; neither may read
an export file.

## 3. Hash and chain

```
hash = "sha384:" + lower-case hex of SHA-384( 0x00 || bytes )
```

- `bytes` are the canonical bytes, with no line feed. The leading byte `0x00` is the leaf form of
  RFC 9162 (`CanonicalEvent:205-210`, `InstallLog:50-54`). A plain SHA-384 of the bytes is a
  different value and is wrong.
- `prev_hash` in a record is the hash of the record before it in the same run. It is a member of the
  record, so the hash of a record covers its link (`CanonicalEvent:93`, `EventChain:67-76`).
- The first record of a run has no `prev_hash` member (`Verifier:290`).
- `seq` starts at 1 and rises by exactly 1. It is given by the one writer inside its write
  transaction, so an honest log has no gap, also when something was lost
  (`daemon/aviaryd/Storage/EventAppend.swift:19-29`).
- The order of a run is the order of `seq`. `ts` may go backwards: a network event carries the time
  its connection began and is stored when it is known.
- A run whose events were made before the chain existed has no bytes, no hash and no link in any
  record. It is `legacy`, is reported as such and is never chained later (`EventChain:57-75`). No
  version ever stored a hash or a link without the bytes. So one that is there in any record says that
  the bytes were taken away, and the run is not `legacy` (section 11, `hash`).

Plain digests of content (a blob, a file, a public key) are SHA-384 **without** the `0x00` byte.

## 4. The event record

Made in `CanonicalEvent:66-122`. The schema name is
`aviary-event/v1`. A record has at most 32,768 bytes (`CanonicalEvent:16`, `:120`).

| Member | Type | Present | Meaning |
|---|---|---|---|
| `schema` | string | always | `aviary-event/v1` |
| `device_id` | string | always | The sender's id, a lower-case UUID of 36 characters, made once |
| `run_id` | string | always | The run, `run_` and a ULID of 26 capitals |
| `seq` | whole number | always | From 1 |
| `event_id` | string | always | A UUIDv7. A handle only; no check uses it |
| `ts` | whole number | always | Time of the event |
| `kind` | string | always | Section 4.1 |
| `origin` | string | always | The part that reported it, section 4.1 |
| `trust` | string | always | Who observed it: `host`, `guest`, `guest-root`, `agent` |
| `outcome` | string | always | `ok`, `error`, `blocked`, `running` |
| `summary` | string | always | At most 200 Unicode scalars, may be empty |
| `prev_hash` | string | from `seq` 2 | Section 3 |
| `actor` | object | see section 5 | Who caused the event |
| `end_ts` | whole number | optional | End of an event that lasted |
| `parent_seq` | whole number | optional | `seq` of another record of the run |
| `tool_use_id` | string | optional | Joins a tool call and its result |
| `attrs` | object | optional | The attributes of the kind. A member that would be `null` is left out |
| `blobs` | object | optional | Name to digests, section 4.3 |
| `attrs_blob`, `attrs_form`, `attrs_omitted`, `blobs_blob`, `summary_cut`, `tool_use_id_cut` | | optional | Section 4.2 |

**Unknown members.** A reader accepts a member of a record it does not know and does not report it
(`Verifier:303-340` looks only at `schema`, `run_id` and `device_id`). This is what lets `v1` grow. A
new member must be optional, and a record without it must keep its old meaning. Anything else needs
`aviary-event/v2`.

### 4.1 Closed lists

| Member | Values |
|---|---|
| `kind` | `system` `user` `context` `assistant` `tool` `process` `file` `net` `dns` `blocked` `checkpoint` `apply` `gap` `alert` `lifecycle` `advisor` `browser` `loss` (`Event:47-57`) |
| `origin` | `host.gateway` `host.share` `host.vm` `host.monitor` `guest.sensor` `guest.terminal` `agent.hook` `agent.otel` (`Event:59-68`), and from 1.1 `runtime` |

On a cluster `host.gateway` is the keeper's gateway helpers and `host.vm` is the keeper itself. No
new origin is made. A writer uses only these values: the Mac's table refuses others
(`daemon/aviaryd/Storage/Schema/Migration0013.swift:16-26`). A verifier accepts an unknown value.

`runtime` is a program that runs the loop of an agent itself and reports what it does, so it is neither a hook nor the host.
Its trust is always `agent`, the weakest one. Such a record proves that the runtime said so at that place in the log, and not that it
is true. An actor in it does not count, a marker in it starts and ends nothing, and a `loss` in it is `columns`. A verifier of 1.0
takes the record as one with an origin it does not know: no fault, and no more trust. The Mac writes no such record.

### 4.2 The five members of a record that did not fit

The code writes them when a record does not fit (`escalate` in
`daemon/aviaryd/Storage/EventChain.swift`). It moves or cuts parts in the order below the table, and
drops no event because of its size.

| Member | Value | Written when | Settled meaning |
|---|---|---|---|
| `attrs_form` | `"raw"` | `attrs` broke the rules of section 2 (a whole number above 2^53, `null` in an array) and moved to a blob | Only together with `attrs_blob`. The blob holds plain JSON text, not canonical. Absent: the blob holds the canonical bytes of `attrs` |
| `attrs_omitted` | `true` | `attrs` had to move and no blob store is open. A store that is open and fails ends the write instead | The attributes are lost and the record says so. Never together with `attrs` or `attrs_blob` |
| `blobs_blob` | `{"sha256", "sha384"}` | The record was still too large, or `blobs` was not a map of names to strings | `blobs` is absent. The blob holds the canonical `blobs` map, or plain JSON text when the map was malformed. The record does not say which; a reader tries the first |
| `summary_cut` | `true` | The record was still too large and `summary` had more than 64 scalars | `summary` holds the first 64 |
| `tool_use_id_cut` | `true` | As above, more than 128 scalars | `tool_use_id` holds the first 128. It then no longer joins safely |

They stay in `v1` with these names, because existing logs hold them. `false` is never written.

**The order.** A writer makes the record, takes the first step that applies, and makes it again until it
fits. Two writers must take the same steps, or they give one event two hashes.

1. `attrs` that break the rules move as `raw`, whatever their size. With no blob store they are omitted.
2. `blobs` that are not a map of names to strings, or have a name that is not ASCII, move as plain JSON.
3. The record is over 32,768 bytes: `attrs` move, also when they are small and `blobs` are what is
   large. With no blob store they are omitted.
4. Still too large: `blobs` move. With no blob store this step is left out.
5. Still too large: both cuts at once, each only where the text is longer than its limit. `tool_use_id`
   is cut also when the cut of `summary` alone would do.

**Where a cut falls, and how it is checked.** A cut is made between
two Unicode code points, never inside one, and counts code points: the first 64 of `summary`, the
first 128 of `tool_use_id`. It can fall between a letter and the accent after it, or inside an emoji
of several code points. A reader that compares a cut text with the full one (the daemon and the
verifier, against the database) asks whether the UTF-8 bytes of the full text **begin with** the UTF-8
bytes of the cut one. It must not ask by characters: to a Swift `String`, `e` is no beginning of `e`
with an accent. A text with no cut is compared by all its bytes.

**Names and depth.** `attrs` with a member name that is not ASCII, or nested so deep that
the record would pass 64 levels, "break the rules" of the first row: they move as `raw`. `blobs` with
such a name moves as well. An event whose `attrs` or `blobs` alone have more than 64 levels is refused:
no reader would take the column back. No writer makes one.

`attrs_blob` is `{"sha256", "sha384"}` and stands in place of `attrs`.

**What cannot be written.** In these cases the write of the event fails, and the caller must treat it
as a lost record:

- a whole number above 2^53 in `seq`, `ts`, `end_ts` or `parent_seq` (`EventChain:117-118`);
- a blob that the open store fails to keep (`EventChain:219`);
- `blobs` that is not a map of names to strings, when no store is open (`EventChain:157-160`);
- an actor on a record whose `trust` is not `host`.

**Rule for markers.** The verifier reads markers only from `attrs` inside the record
(`Verifier:353-376`). So the attributes of a `lifecycle` or `loss` record, and a `system` record with
`sealUnavailable`, must stay small enough never to move. Long lists go to a blob of their own. The
new members `actor` and the ones of this section never move.

### 4.3 `blobs`

Each member name is the part (`requestBody`, `text`, ...). Its value is one of
(`CanonicalEvent:250-274`):

| Value | Meaning |
|---|---|
| `{"sha256": hex, "sha384": hex}` | 64 and 96 lower-case hex digits, no algorithm in front: the member's name says it. Both are of the content, not of the compressed file |
| `{"sha256": hex, "fault": text}` | The SHA-384 is not known. `fault` is `no-store`, `missing`, `unreadable`, `digest-mismatch` or `no-digest` (`EventChain:193-202`) |
| `{"name": text, "fault": "not-a-digest"}` | The event named something that is no digest |

A verifier does not read blobs. It proves that the digests did not change, not that a stored
body still matches them. The store checks the SHA-256 of a body each time it is read
(`daemon/aviaryd/Storage/BlobStore.swift:461-488`). An export holds no bodies.

### 4.4 A run that is not a coding agent

Nothing a coding agent adds was ever required, so a `command` run needs no new form.

| Always there | Never required |
|---|---|
| The members marked "always" in section 4 | `tool_use_id`, `parent_seq` |
| One start marker, heartbeats, one end marker | The kinds `user`, `assistant`, `tool`, `context`, `advisor`, `browser` |
| The host's own events: network, `blocked`, `alert`, `loss` | Every key of `attrs` in sections 2, 3 and 5 of the trace contract |

Absence of agent events is never a fault. A reader shows no turns and no tokens; it does not show
zero. A `command` run writes its program as an `exec` with the id `main`, so the
arguments of the program are in the record and a reader can tell the two sorts of run apart.
**Cluster only.**

### 4.5 Examples

From the fixture `shared/AviaryKit/Tests/AviaryKitTests/Fixtures/canonical-event-v1-minimal.json`
(293 bytes):

```json
{"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11","kind":"lifecycle","origin":"host.vm","outcome":"ok","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":1,"summary":"Run started","trust":"host","ts":1766000000000000}
```

Its hash, from the `.hash` file beside it:

```
sha384:7bff0ad11bdb92628828fb722efa084b4e0d90e5e64f4a1a5ee6713bec231a1c4f2cb52371ee45ae37e6ff0461d7f305
```

From the fixture `canonical-event-v1-full.json` (736 bytes), whose `prev_hash` is the hash above.
The `sha256` of 64 times `a` and the `sha384` of 96 times `b` are stand-ins:

```json
{"attrs":{"list":[1,2.5,"x"],"state":"running"},"blobs":{"requestBody":{"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","sha384":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","end_ts":1766000000500000,"event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11","kind":"net","origin":"host.gateway","outcome":"error","parent_seq":3,"prev_hash":"sha384:7bff0ad11bdb92628828fb722efa084b4e0d90e5e64f4a1a5ee6713bec231a1c4f2cb52371ee45ae37e6ff0461d7f305","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":4,"summary":"café \"x\"","tool_use_id":"toolu_1","trust":"agent","ts":1766000000000001}
```

```
sha384:0b2f65bfec3bc6f0b1a776fe32d92ebff29494e1c137ab59c043c8ac0fcc0f1128e420372ebe4eb598c89ff641c56403
```

The form, both hashes and the link were computed again for this contract with a separate program
that shares no code with Aviary. All agree. The two fixtures share the link but not the numbering
(`seq` 1, then 4), so they are not a valid chain.

### 4.6 A record of a service

A service that is no run can chain and seal a log of its own acts: who signed in, who changed a role. Its schema is
`odin-event/v1`. The hash, the chain, the seal and the export file are the ones of a run. **Not on the Mac:** no Mac writes
such a log, and the verifier there answers `schema`.

| Member | Type | Present | Meaning |
|---|---|---|---|
| `schema` | string | always | `odin-event/v1` |
| `device_id`, `event_id`, `seq`, `prev_hash` | | as in section 4 | The same. `device_id` is the sender |
| `run_id` | string | always | The stream, in the form of a run's id. A service with one stream uses one id for ever |
| `ts` | whole number | always | When it happened |
| `seen_ts` | whole number | always | When the sender learned it |
| `action` | string | always | A dotted name of 1 to 128 characters: parts of `a-z`, `0-9`, `-`, `_` |
| `outcome` | string | always | `ok`, `error`, `blocked`, `running` |
| `trust` | string | always | `service` or `relayed`, below |
| `source` | string | always | The system that the event is from, 1 to 128 bytes, no character below U+0020 and no U+007F |
| `source_id` | string | always with `relayed` | Its id there, 1 to 512 bytes, the same characters |
| `actor` | object | optional | Section 5. Absent when nobody knows who acted |
| `targets` | array | optional | What it was done to: objects with `type` (as `action`, at most 64) and `id` (as `source_id`) |
| `attrs` | object | optional | The service's own. Nothing moves to a blob, so the record must fit into 32,768 bytes |

- `service`: the sender is the system that acted, and it wrote the record as it acted.
- `relayed`: the sender fetched the event later. The record is the word of `source`. What happened to it before `seen_ts`
  nobody can prove. A verifier counts these records and says so beside its answer.
- A verifier is stricter here than with a run: a value of `trust` or `outcome` outside the list, and every member that has
  not its form, is `columns`.
- There are no markers, no heartbeats and no `loss`. So a good answer says that no record was changed or taken away up to the
  seal. It does not say that the service wrote one for every act.
- All records of a log have the schema of the first one. Another known schema in between is the fault `schema`. Who expects a run
  asks for a run: a log of a service is never the answer to that.

Example, the second record of a log:

```
{"action":"user.sign-in","actor":{"id":"anna@example.com","kind":"person","vouched_by":"odin","voucher_id":"odin-1"},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a12","outcome":"ok","prev_hash":"sha384:5e8dadbc3e8cf66bcb2ed529d2d200431f1323c424def29df78753d3d1577fc1b2bd57e67a6870eab2214256c738a9bd","run_id":"run_01K2SERV1CE000000000000000","schema":"odin-event/v1","seen_ts":1766000092000000,"seq":2,"source":"directory","source_id":"audit/4711","trust":"relayed","ts":1766000002000000}
```

## 5. The actor

An optional member `actor` of `aviary-event/v1`: who caused this event.

| Member | Type | Present | Value |
|---|---|---|---|
| `kind` | string | always | `person`, `key`, `program`, `system` |
| `id` | string | for `person` and `key`, else absent | 1 to 512 bytes of UTF-8, no character below U+0020 and no U+007F |
| `vouched_by` | string | always | `mac`, `cluster`, `odin` |
| `voucher_id` | string | only and always with `odin` | The id of the Odin installation, same limits as `id` |

| `kind` | Means |
|---|---|
| `person` | A signed-in user asked for it |
| `key` | A program asked for it with a key of its own. `id` is the public name of the key, never the key |
| `program` | The program in the run asked for it, for example an access request |
| `system` | Aviary did it by a rule: a time limit, a restart after a stop, a lost keeper |

| `vouched_by` | Who says so | `id` |
|---|---|---|
| `mac` | The Mac's daemon | `uid:` and the user's number, for example `uid:501`. The name of the person is not written: an export leaves the Mac, and the number is enough beside `device_id` |
| `cluster` | The cluster's API server, through the stamp on `Run` and `RunAccess` | The user name as the API server gave it. A name that starts with `system:serviceaccount:` has the kind `key`, every other name `person` |
| `odin` | The Odin installation in `voucher_id` | The id of the user or of the key there |

An id that breaks the limits is never cut: the call is refused, because an act whose author cannot
be written must not happen.

**Display.** An id may hold characters that mislead the eye: U+0080 to U+009F, marks that turn the
direction of text such as U+202E, and characters with no width. A reader shows control, format and
direction characters (the Unicode categories Cc and Cf) and the separators U+2028 and U+2029 as
escapes, for example `\u{202E}`. This is a
rule for display only. The stored bytes stay, and a comparison uses them.

A program shows an actor as one text, who and then who says so, for example
`uid:501, says this Mac` (`shared/AviaryKit/Sources/AviaryKit/Models/EventActor.swift`):

| The record | Text |
|---|---|
| No `actor`, or a trust other than `host` | `not recorded` |
| `actor` has another form, an unknown member, `kind` or `vouched_by`, or breaks a limit above | `not known to this version` |
| `kind` = `person` | the `id` |
| `kind` = `key` | `the key ` and the `id` |
| `kind` = `program` | `the program in the run` |
| `kind` = `system` | `Aviary` |
| `vouched_by` = `mac`; `cluster`; `odin` | after it `, says this Mac`; `, says the cluster`; `, says Odin ` and the `voucher_id` |

**What it proves.** The sender recorded what the voucher said. `mac` says that Aviary's own program,
run by that user, sent the call; it does not say that a human pressed a button. `odin` says that the
server claimed it; a server can act as any of its users.

A missing actor is not a fault, also on a record that must have one. So the verdict "valid" never
means "we know who".

**Which records carry it.**

| Record | Actor | On the Mac |
|---|---|---|
| Start marker | always | written |
| End marker, pause, resume, and the records `event` = `standby` and `wake` beside them | when a person, a key or a rule of Aviary caused it; absent when the program ended or failed by itself | written |
| An access request answered; a network rule added or removed in a live run; a person's step in the agent browser; a change of a control by a person | always | written |
| An access request raised by the program in the run | `program` | written |
| A run started again by Aviary | `system` on its start marker | written |
| `exec`, shells, files, control | as stated there | **cluster only** |
| Every other record | never | |

On a Mac, in the cases that need a choice:

- `person`: a stop, a pause by hand, a terminal that attaches or sends input to a run on standby, the
  mark "keep running", an answer in the dialog.
- `system`: the time limit, the daemon's own stop, a gateway that ended, a client that went away before
  its start was answered, the idle clock, the sleep of the Mac, a full disk, an access request answered
  by a policy, by a rule of the session or because nobody can answer, and a rule for one use that is
  taken out when its time is over.
- Nobody: an access request that expired or was dropped, and the record after a crash.

"A rule of Aviary" means what `system` means above: a time limit, a restart, a lost keeper. It never
means a network rule. A network rule changed on an ended run, for its next start, writes no event
today (`addForNextStart` and `removeForNextStart` in
`daemon/aviaryd/Daemon/Service/LiveServeServices.swift`), so there is nothing to carry an actor.

Only records with `trust` = `host` carry an actor. A reader ignores an actor in any other record. The
older attribute `actor` inside `attrs` of a `browser` event (`agent` or `person`) stays as it is; it
names a side, not a person.

**What a verifier does.** Its verdict never depends on the actor. No actor, an unknown `kind`, an
unknown voucher, an unknown member inside `actor` and a malformed actor are all no fault. A reader
shows "not recorded" for the first and "not known to this version" for the others. It never guesses.
One limit: the reading rules of section 2 hold inside `actor` too. A `null`, a name written twice or a
name that is not ASCII there makes the whole record unreadable (`columns`, and `link` when it is not
the first record).

**Why a member of `v1` and not a `v2`.**

- Logs that exist keep their bytes and stay valid: nothing in them changes.
- An older verifier accepts a record with the member: it hashes the bytes, and it looks at no
  unknown member (`Verifier:269`, `:307-333`). It is right to: the log is whole.
- With `v2` an older verifier would report the fault `columns` for every record
  (`Verifier:312`), whose meaning is "a column differs from the record". It would call an honest log
  faulty.

| Option refused | Reason |
|---|---|
| `aviary-event/v2` | An older verifier would fail honest logs and name the wrong cause |
| Keys inside `attrs` | `attrs` can move to a blob, is free per kind, and `browser` refuses unknown keys |
| One actor per run, on the start marker only | Several people can act in one run |
| The actor in the installation log or the seal | Neither names single events; a seal refuses unknown members |
| A signature of the actor on each event | Nobody asked for it, and a Mac has no key per person |

Example, made for this contract from the minimal fixture with the member added:

```json
{"actor":{"id":"uid:501","kind":"person","vouched_by":"mac"},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11","kind":"lifecycle","origin":"host.vm","outcome":"ok","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":1,"summary":"Run started","trust":"host","ts":1766000000000000}
```

```
sha384:ed6c3d879422d1b19e67f0e612921f7f669b11cdd9d0624922ea41e3f63a6a902a735e1fc3136162f045bec3e391f972
```

## 6. Loss, markers and notes of the host

All have `trust` = `host`. The verifier takes markers from no other trust (`Verifier:359`).
The same holds for `loss`. A `loss` with another trust is `columns` and is not counted.

### 6.1 `loss`

Kind `loss`, `outcome` = `error`, exactly these five attributes (`LossEvent:6-49`); the writer
refuses any other form (`daemon/aviaryd/Storage/Records.swift:411-414`).

| Attribute | Value |
|---|---|
| `what` | `queue` `row` `blob` `capture` `drop-kinds` `unbound` `batch` `event` |
| `count` | Whole number, at least 1. For `batch`: one batch whose size is not known |
| `fromTs`, `toTs` | Times, `fromTs` not after `toTs` and not below 0 |
| `reason` | Text, not empty |

`ts` is `fromTs` and `end_ts` is `toTs`. A loss is reported, not a fault. **It never excuses a gap in
`seq`:** what was lost never had a number. On a cluster a keeper that was lost with records in its
spool gives one `batch` loss.

Example, made for this contract from the values of `appendCrashLoss` (`Sink:1252-1279`):

```json
{"attrs":{"count":1,"fromTs":1766000000000000,"reason":"the daemon ended without a clean stop","toTs":1766000007000000,"what":"batch"},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","end_ts":1766000007000000,"event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a17","kind":"loss","origin":"host.gateway","outcome":"error","prev_hash":"sha384:7bff0ad11bdb92628828fb722efa084b4e0d90e5e64f4a1a5ee6713bec231a1c4f2cb52371ee45ae37e6ff0461d7f305","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":7,"summary":"Records lost: 1 batch (the daemon stopped)","trust":"host","ts":1766000000000000}
```

### 6.2 Markers

A marker is a record of kind `lifecycle`, origin `host.vm`, whose `attrs.marker` is a text
(`lifecycleEvent`, `RunHeartbeats` and `SleepMarkers` in `Parts`). Every version since 0.5.4, the first
with markers, wrote this origin. A `lifecycle` record of trust `host` with a text in
`attrs.marker` and another origin is `columns`, and it counts as no marker.

| `marker` | Written | Other attributes |
|---|---|---|
| `start` | At the first move to Running, once. It need not be `seq` 1: an event of the start can come before it | `state` = `running`; `clock` = `host-realtime`; `policy`: the text `none`, or `{"id", "version", "source", "sha384"}` with the bare hex digest of the document; `source` may be `server`, a server's document also has `fetchedAt` (microseconds), and when several documents took part `layers` names each with the same members, strongest first, while the members beside it are those of the first; absent when not known; `heartbeatSeconds`, below |
| `heartbeat` | While the run is running or paused, every `log.heartbeatSeconds` (60 unless set; 15 to 600) | none |
| `sleep`, `wake` | When the Mac sleeps and wakes. A cluster writes neither | none |
| `end` | At the move to an end state, once, by the run's own writer | `state` = `completed`, `failed` or `interrupted`; `reason` = `time-limit`, `model-call-limit` with `modelCallLimit`, the limit, or `model-gateway-ceiling`, when so. On a cluster `reason` is one of the run API's `EndReason`, with a hyphen for each underscore: `exited`, `paused`, `stopped`, `time-limit`, `idle`, `keeper-lost`, `not-supplied`, `not-started`, `machine-lost`. With `failed` a cluster also writes `failure`, the code of the run API, and `failureText`, one sentence for a person. A Mac writes only `time-limit`; a verifier takes any text |

- **The interval.** The start marker may hold `heartbeatSeconds`: the time between two
  heartbeats, a whole number of seconds from 15 to 600, the range of the setting. The writer always
  writes it. The verifier's limit for `heartbeat-gap` is 2.5 times it and never below 150 s:

  | `heartbeatSeconds` | absent, or 15 to 60 | 120 | 600 |
  |---|---|---|---|
  | Limit | 150 s | 300 s | 1,500 s |

  A value of another type, with a fraction or outside the range is `columns` at the start marker, and
  the limit is then 150 s. When a run has two start markers, each holds until the next one.
- **Which value holds on a Mac.** The daemon reads the setting once, when it starts
  (`GlobalLimits(setup.config.settings)` in `LiveServeServices.swift`), and gives it to
  `RunHeartbeats`. A change of the setting reaches no run before the daemon starts again, and a run
  never outlives the daemon that started it. So one run has one interval. A run that goes on after a
  restart is a new run with a start marker of its own; `recordRestart` writes a note into the old and
  the new run, no marker, and changes no interval.
- `failClosed` = `false` stands on the first `lifecycle` record of a run whose project turned fail
  closed off.
- `lifecycle` records without a marker are normal: a pause (`state` = `paused`), a resume
  (`state` = `running`), `event` = `standby` or `wake`.
- A run that failed before it ran has an end marker and no start marker. That is no fault.
- **An end that the core wrote.** On a cluster a keeper may never have written anything of a run that its own word says
  never began. The core then writes the end marker, with `closedBy` = `core` and `basis` = `place` beside `state` and
  `reason`, and no `actor`. With `reason` = `stopped` it also has `stoppedBy` = `not known`, since the place does not say
  who stopped the run; the missing actor does not mean here that the program ended by itself. A verifier's verdict does not
  change; it says beside it that the core wrote the end (`aviary-run verify`: `closed_by_core`). A Mac writes none of these.
- After a crash the daemon moves the run to `interrupted` with **no** end marker. The verifier says
  `not-ended`. That is the honest answer: nobody saw the end. When the crash came before the run was
  running, it says `not-ended` only.
- **Records after the end marker are allowed.** The daemon writes a note `keep-running` into an ended
  run and seals it again (`recordRestart` in `Parts`). The `run-head` entry then names an earlier
  record than the last, which is valid. A loss, an access request, a setting or a file
  change can come late as well. Whoever writes to a run that has ended seals it in the same
  transaction, once, however many records it wrote (`daemon/aviaryd/Storage/LateSeals.swift`). A crash
  leaves the records and the seal, or neither. It signs only what it wrote itself: the seal needs a
  valid one directly below its first record. With no keys the record stays and the
  installation log gets `seal-unavailable`.
- A writer writes one start marker per run, also when a second keeper takes over. A second one is no
  fault for the verifier: only the holder of the log could have put it there, and he
  could as well have left it out.

Records made for this contract from the values of `cleanEvents()` in
`shared/AviaryKit/Tests/AviaryKitTests/LogVerifierTests.swift:39-47`. The test uses random event ids;
fixed ones stand here. Start marker, heartbeat, end marker (`seq` 1, 3 and 5; `seq` 2 and 4 are left
out here):

```json
{"attrs":{"marker":"start","state":"running"},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11","kind":"lifecycle","origin":"host.vm","outcome":"ok","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":1,"summary":"e","trust":"host","ts":1766000000000000}
{"attrs":{"marker":"heartbeat"},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a13","kind":"lifecycle","origin":"host.vm","outcome":"ok","prev_hash":"sha384:5af1f16d51c1e3284a5c5f64cab7deb126df5e38948304221d5d1e6950611bc5063b8ac00e0c3301bee965b718b49ca1","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":3,"summary":"e","trust":"host","ts":1766000060000000}
{"attrs":{"marker":"end","state":"completed"},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a15","kind":"lifecycle","origin":"host.vm","outcome":"ok","prev_hash":"sha384:d3903a0fcdd322314f1fc01e040b44ef263127fc72a4daa5b50bd2a358ce105a58fd5c3eaf775b9d06f394a4f2654074","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":5,"summary":"e","trust":"host","ts":1766000150000000}
```

The hash of the last one, the head of that chain:

```
sha384:c1976df0ef47158b2083d036c87ecc9c828b30a7baa0afa19ee49d3026554fd4eb1114d2620f25b452c75dc5411a045d
```

### 6.3 Notes a verifier reads

| Record | Effect |
|---|---|
| `system` with `sealUnavailable` = `true` and `reason` | Fault `seal-unavailable` (`Verifier:360`, `Seals:346-367`) |
| `lifecycle` with `failClosed` = `false` | Reported: the no-loss claim does not hold for this run |

A verifier interprets no other attribute.

## 7. New events: exec, shells, files, control

**Cluster only: the Mac writes none of them.** They use kinds that exist, so no table needed a change and an
older verifier accepts them. All have `origin` = `host.vm` and `trust` =
`host`. Attribute names are written as in the rest of `attrs`. Digests are `sha384:` and hex of the
content. A stream of 0 bytes has its size and no digest.

**What the host saw and what it was told.** The keeper passes the streams, so arguments, sizes,
digests and times are its own observation. Some values it only hears from the guest program inside the
machine: how an `exec` ended (`exit`, `signal`, and with them the `reason`), and what a clone brought
(`files`, `bytes` and the list). Root in the machine can forge all of these, though the record has
`trust` = `host`. So the record names them: the attribute `fromGuest` is an array of the names of the
attributes and blobs in this record that only the guest reported, in the order of section 2. It is
absent when there are none. A reader marks each of them as reported from inside the machine.

**Text that is not UTF-8.** A file name can be such, and has the form `path_b64`. For
`argv`, `cwd` and `user` there is no such form: the call is refused.

### 7.1 `exec` and shells: kind `process`

| Attribute | Type | In | Value |
|---|---|---|---|
| `act` | text | all | `exec` or `shell` |
| `step` | text | all | `opened`, `joined`, `closed` |
| `id` | text | all | Joins the steps. 1 to 64 of `a-z 0-9 -`, unique in the run. `main` is the run's own program |
| `argv` | array of text | `opened` of an `exec` | The program and its arguments, complete |
| `cwd`, `user` | text | `opened` | The working folder and the user in the machine. Absent when the caller named none |
| `reason` | text | `closed` | `exited`, `signal`, `time-limit`, `stopped` (somebody asked), `run-ended`, `lost` (the way to the guest broke), `not-started` |
| `exit` | whole number | `closed`, only with `exited` | 0 to 255. Always named in `fromGuest`, with `reason` |
| `signal` | text | `closed`, only with `signal` | For example `SIGKILL`. Always named in `fromGuest`, with `reason` |
| `durationMs` | whole number | `closed` | From `opened` |
| `stdinBytes`, `stdoutBytes`, `stderrBytes` | whole number | `closed` | Bytes the keeper passed. A shell has no `stderrBytes`: a terminal is one stream |
| `stdinDigest`, `stdoutDigest`, `stderrDigest` | text | `closed` | Of the same bytes |
| `cut` | yes or no | `closed` of `main` | `true` when the keeper kept only the beginning of an output for the result: it went over its limit, or could not be written. Absent when all was kept |
| `stdoutKept`, `stderrKept` | whole number | `closed`, only with `cut` | How many of the first bytes were kept of that output. The counts and the digests above are still over all bytes |
| `bodies` | text | `closed` | `stored`, or `policy-off` when the policy keeps no bodies |

- `outcome` is `ok`; `error` when `reason` is `lost` or `not-started`; `blocked` when the policy
  refused the `exec` (then `opened` is the only record). An `exit` other than 0 stays `ok`: the act
  was carried out.
- Actor: on `opened` who asked; on `joined` who joined one that runs. On `closed` when a person, a key
  or a rule of Aviary ended it: `stopped` has who asked, `time-limit` has the kind `system`, and
  `run-ended` has the actor of the run's end marker, if that has one. On `exited`, `signal`, `lost`
  and `not-started` there is none.
- `summary` is fixed: `Exec opened`, `Shell joined` and so on. It holds no argument.
- Standard input is measured because `sh -s` with a script on its input would otherwise show nothing.
- Environment variables are not recorded, neither name nor value: they are where callers put secrets.
- Arguments are recorded in full and can hold a secret the caller put there. The run API must say so.
- Bodies are blobs named `stdin`, `stdout` and `stderr`. They are stored in full or not at all. Where
  a body could not be stored there is a `loss` record. With `policy-off` the digest still lets a
  person test a guess of a short output; the page that shows it says so.
- The record can pass 32,768 bytes through a long `argv`. Then `attrs` moves to a blob as in section
  4.2. Nothing is cut. When the attributes of `opened` cannot be stored, the start is refused: a
  record with `attrs_omitted` would hide what ran.

### 7.2 Files moved in and out: kind `file`

Today's `file` events are changes in the workspace and have `origin` = `host.share`. These have
`host.vm` and `act` = `move`, so readers can tell them apart.

| Attribute | Type | Value |
|---|---|---|
| `act` | text | `move` |
| `direction` | text | `in` or `out` |
| `via` | text | `upload`, `clone`, `download`, `result`, `state` (what a run keeps for the next one of its chain) |
| `path` | text | The path in the machine, for one file |
| `path_b64` | text | In place of `path` when the name is not UTF-8: base64 of its bytes. The same name as in the list below |
| `files` | whole number | How many files moved. For a clone named in `fromGuest` |
| `bytes` | whole number | Their size together. For a clone named in `fromGuest` |
| `digest` | text | For one file or one archive: of the bytes that crossed. Absent for a clone |
| `url` | text | For a clone: the address, without a user, a password or a query |
| `ref` | text | For a clone: the branch, tag or commit that was asked for. Absent for the default branch |
| `commit` | text | For a clone: the commit that the machine says it has |
| `excluded` | array of text | For a clone: the files that match the exclusion list. A name that is not plain text is quoted |
| `excludedCount` | whole number | For a clone: how many match, also when `excluded` is absent |
| `listOmitted` | text | Why there is no list, or no `excluded`: `too-many` or `too-large` |
| `reason` | text | Why it was refused or failed, when `outcome` is `blocked` or `error` |

- Files that the machine could not take into a result have a record of their own, with `act`, `direction`, `via`,
  `path`, `unreadCount` (how many) and `unread` (the first of their names), both named in `fromGuest`.
- One record for each transfer. More than one file, or a clone: the blob `list` names each file. It
  is a canonical JSON array of `{"path" or "path_b64", "bytes", "digest"}`, ordered by the bytes of
  the path. The policy for bodies does not reach it.
- **Limit of the list:** at most 10,000 names and 1 MiB (1,048,576 bytes). Above either there is no
  list, not a cut one. `files` still has the count and `listOmitted` the reason. The guest makes the
  list of a clone, so without a limit it could make it as large as it likes.
- A clone's `list` is what the guest reported after the clone, and `fromGuest` names it. Files that match the exclusion list
  are marked there with `"excluded": true`. They do not go into the start marker.
  Without a list the marks are not there either, and a reader says so.
- Actor: always. The result at the end of a run that nobody asked for has the kind `system`.
- The content is not a blob of the record. The core keeps results and uploads in its own store.

On a cluster the record of an upload has as its actor who sent the files through the core, when the core knows it.

### 7.3 Control of the program: kind `system`

| Attribute | Type | Value |
|---|---|---|
| `note` | text | `control` |
| `control` | text | `mode` (a setting of the program), `signal` (to an `exec`), `extend` (more time) |
| `value` | text | At most 256 bytes: the new mode, the signal's name, the new limit in minutes |
| `id` | text | The `exec`, for `signal` |

Actor: always. `outcome` = `blocked` when the policy refused it. Stop, pause and resume are not
here: they are `lifecycle` records with an actor. On the Mac the notes the daemon writes today stay
as they are and get an actor when a person caused them.

### 7.3a What the network rule of a cluster covers: kind `system`, `note` = `wall`

The keeper writes these right after the start marker, before the program's `opened` record. No actor.

| `wall` | Other attributes | Says |
|---|---|---|
| `targets` | `targets`: an array of `name`, `address` (ip:port) and `confirmedAt` (RFC 3339, UTC) | At which addresses the operator saw somebody listen. The machine tried them and reached none |
| `node` | `state` = `open` | The rule does not cover the machine's own node: something answered there. The summary names what else was reached on it. No root is granted in the run |
| `node` | `state` = `unknown` | Nothing answered on that node, and nobody saw that something listens there. No root is granted in the run |
| `exceptions` | `exceptions`: an array of `host`, `port` and `reason` | The administrator opened these services of the cluster for this run (`guardExceptions`). The rules of the run still decide |
| `shared-node` | none | The level is below `vm` and the ClusterPolicy lets the machine and its keeper share a node, and so its kernel (`sharedNode`) |

A node that is covered has no record. `open` can follow later in the run, also after `unknown`.

**The level `vm` on a cluster.** Two records of the kind `system`, from the keeper (host):

| `note` | Other attributes | Says |
|---|---|---|
| `machine` | `level` = `vm`, `runtimeClass`, `kernel` (as the guest said it), `nodeKernel` when the machine's node is known | Right after the start marker: the guest's kernel is that of no node. It is the guest's word, held against the nodes |
| `root` | `answer` = `allow`, `grantedBy` = `ClusterPolicy`; actor: who started the run | Before `opened`: the program starts as root. From here the tunnel and the pod's filter (walls 1 and 2) do not count; only the cluster's rule holds, and what it stops may not be recorded. The count of dropped packets (`drops`) is not taken in such a run, so its absence says nothing |

The start marker's form has no member for a level, so these are records of their own.

A wall that falls while the program runs is a record of the kind `alert` with `alert` = `wall`, `detail`, and where they
are known `listener` (the address that was reached) and `visitor` (who came). It stands before the end marker.

### 7.3b The line to the Mac of a run on a cluster: kind `system`, `note` = `line`

| `step` | Other attributes | Says |
|---|---|---|
| `allowed` | `channels`: an array of `sign`, `model`, `files` | At the start: what the run may ask the Mac of its person for. Actor: who made the run |
| `up`, `down` | | The line stands, or is broken. No actor. At most one record in 5 seconds, so a shorter break is not in the log |

A run that needs its Mac for all that it does (`model`, `files`) stands still when the line was broken for 30 seconds. Its
records have `note` = `standby`, the kind `system` and no actor. `step` = `begun` has `since`, when the line broke, and says that
every process of the program was stopped and none was ended. `step` = `over` says that they go on.

A run with `files` has records with `note` = `live-folder`, the kind `system` and no actor. `step` = `begun`: the first copy of the
folder is in the run. `step` = `over`: the last changes are on the Mac. `step` = `lost`: they did not get there, and are in the result of
the run. The records do not name the files.

Each question for a signature is a `note` = `access-request` with `kind` = `ssh`, as in 7.3, with the steps `raised`, `answered`,
`expired` and `dropped` (the program that asked is gone). `target` is `user@host` or `a commit or a tag`. It has `fingerprint`, the
key of the person, and for a connection `hostKey`, the key that the server proved. Each signature is one `answered` with `once` or
`session`, and its actor is who made the run. A question that the Mac did not show to the person is an `answered` with `deny`,
without an actor and with `refused`: `not_chosen` (another key), `not_known` (no connection or commit that it could check) or
`no_key` (it could not sign).

### 7.4 Order against the network's events

1. The `opened` record is durable (in the keeper's spool) before the process starts. If it cannot be
   stored, the process is not started.
2. The keeper has one spool and one order. So every network event an `exec` caused has a higher
   `seq` than its `opened` record.
3. Nothing holds the other way. A network event can come after `closed`: a connection is recorded
   when it is known, and a process can leave another one behind.
4. The record does not say which process caused a network event. A reader may show both on one time
   line. It must not claim a cause.
5. Bodies are stored before `closed`. Every open `exec` and shell gets `closed` before the end marker,
   with `run-ended`. After a lost keeper it has none; a verifier reports no fault, a reader shows
   "end not recorded".

### 7.5 Examples

Made for this contract; no test holds them. `prev_hash` is the one of the minimal fixture in each,
so they show the form and are not a chain. The digests are of real bytes: standard input is `make test`
and a line feed (10 bytes), standard output is `ok` and a line feed (3 bytes), and so is the file.

```json
{"actor":{"id":"alice@example.com","kind":"person","vouched_by":"cluster"},"attrs":{"act":"exec","argv":["sh","-s"],"cwd":"/workspace","id":"x1","step":"opened","user":"agent"},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a12","kind":"process","origin":"host.vm","outcome":"ok","prev_hash":"sha384:7bff0ad11bdb92628828fb722efa084b4e0d90e5e64f4a1a5ee6713bec231a1c4f2cb52371ee45ae37e6ff0461d7f305","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":2,"summary":"Exec opened","trust":"host","ts":1766000002000000}
{"attrs":{"act":"exec","bodies":"stored","durationMs":412,"exit":0,"fromGuest":["exit","reason"],"id":"x1","reason":"exited","stderrBytes":0,"stdinBytes":10,"stdinDigest":"sha384:79921d7195eea6a3a6fa9db6e89d9f07925db93a8555e6543668475897dee8c55ba615b849db6ea0a9671bc70f7d78f8","stdoutBytes":3,"stdoutDigest":"sha384:1b9ca5ca996f6891817137f12db2fbbbb78c5fab2da55fd939d821f17182a752d872c8bfe7b207bcc97117a82c605350","step":"closed"},"blobs":{"stdin":{"sha256":"cfa5c4526386239681bc6cdb4563c86551da2ef1325ecc9c20b48ae2cf97df9a","sha384":"79921d7195eea6a3a6fa9db6e89d9f07925db93a8555e6543668475897dee8c55ba615b849db6ea0a9671bc70f7d78f8"},"stdout":{"sha256":"dc51b8c96c2d745df3bd5590d990230a482fd247123599548e0632fdbf97fc22","sha384":"1b9ca5ca996f6891817137f12db2fbbbb78c5fab2da55fd939d821f17182a752d872c8bfe7b207bcc97117a82c605350"}},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a13","kind":"process","origin":"host.vm","outcome":"ok","prev_hash":"sha384:7bff0ad11bdb92628828fb722efa084b4e0d90e5e64f4a1a5ee6713bec231a1c4f2cb52371ee45ae37e6ff0461d7f305","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":3,"summary":"Exec closed","trust":"host","ts":1766000003000000}
{"actor":{"id":"alice@example.com","kind":"person","vouched_by":"cluster"},"attrs":{"act":"shell","cwd":"/workspace","id":"x2","step":"opened","user":"agent"},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a14","kind":"process","origin":"host.vm","outcome":"ok","prev_hash":"sha384:7bff0ad11bdb92628828fb722efa084b4e0d90e5e64f4a1a5ee6713bec231a1c4f2cb52371ee45ae37e6ff0461d7f305","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":4,"summary":"Shell opened","trust":"host","ts":1766000004000000}
{"actor":{"id":"alice@example.com","kind":"person","vouched_by":"cluster"},"attrs":{"act":"move","bytes":3,"digest":"sha384:1b9ca5ca996f6891817137f12db2fbbbb78c5fab2da55fd939d821f17182a752d872c8bfe7b207bcc97117a82c605350","direction":"in","files":1,"path":"/workspace/a.txt","via":"upload"},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a15","kind":"file","origin":"host.vm","outcome":"ok","prev_hash":"sha384:7bff0ad11bdb92628828fb722efa084b4e0d90e5e64f4a1a5ee6713bec231a1c4f2cb52371ee45ae37e6ff0461d7f305","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":5,"summary":"File moved in","trust":"host","ts":1766000005000000}
{"actor":{"id":"key_01HZ","kind":"key","vouched_by":"odin","voucher_id":"inst_01HZ"},"attrs":{"control":"mode","note":"control","value":"plan"},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a16","kind":"system","origin":"host.vm","outcome":"ok","prev_hash":"sha384:7bff0ad11bdb92628828fb722efa084b4e0d90e5e64f4a1a5ee6713bec231a1c4f2cb52371ee45ae37e6ff0461d7f305","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":6,"summary":"Control: mode","trust":"host","ts":1766000006000000}
```

## 8. The seal

A seal is one canonical JSON object that names a head and carries signatures
(`Seal:45-92`, `:218-239`).

| Member | Type | Present | Value |
|---|---|---|---|
| `schema` | string | always | `aviary-seal/v1` |
| `device_id` | string | always | The sender |
| `scope` | string | always | `run` or `install` |
| `run_id` | string | exactly with `scope` = `run` | The run |
| `head` | string | always | The hash of the record at `seq` (run) or of the entry with that id (install) |
| `seq` | whole number | always | At least 0. How far the seal reaches |
| `ts` | whole number | always | When it was made, by the sender's clock |
| `policy` | string | always | `hybrid` or `pq`: what the sender aimed at. It never lowers what a verifier asks |
| `signatures` | array | always | Entries of exactly `alg`, `key_id`, `sig` |

Any other member makes the seal malformed (`Seal:288-293`). So a seal cannot grow inside `v1`.

**The signed message** is the prefix and then the canonical bytes of the seal **without** its member
`signatures`:

```
"aviary-seal/v1\n" || canonical bytes of the other members
```

The prefix is 15 bytes; `\n` is one line feed.

| `alg` | Signature | `sig` holds | Raw public key | Private key kept as |
|---|---|---|---|---|
| `ml-dsa-87` | FIPS 204 ML-DSA-87 over the message, empty context | base64 of 4,627 bytes | 2,592 bytes | the seed, 32 bytes |
| `ecdsa-p384-sha384` | FIPS 186-5 ECDSA on P-384 over the SHA-384 of the message | base64 of the strict DER form | X and Y, 96 bytes, **no** `0x04` in front | 48 bytes |

- `key_id` is `sha384:` and hex of the plain SHA-384 of the raw public key (`Seal:201-203`).
- base64 is the standard alphabet with padding. A `sig` that does not encode back to the same text is
  malformed (`Seal:332`).
- Strict DER is the shortest form: a SEQUENCE of two positive INTEGERs, each length in its shortest
  form, no needless zero byte in front, and nothing after it. An r or s of 0 is refused. CryptoKit
  and Go both refuse every other form, so nothing changes in the code.
- Both signers sign the same message. The daemon always makes both signatures, ML-DSA-87 first, also
  under `pq` (`daemon/aviaryd/Storage/SealKeys.swift:71`).
- ML-DSA signing is random, and an ECDSA signature can be turned into a second valid one. So a seal
  has no single byte form. Name a seal by scope, run, `seq` and `head`, never by a digest of itself.
- That both languages agree on keys, prefix and signatures is shown by the vectors (section 16).

**Checking one seal**, in this order (`Seal:246-285`). The first failure ends it.

| Step | Failure |
|---|---|
| 1. At most 65,536 bytes; strict JSON, and the bytes are its canonical form | malformed |
| 2. An object with an array `signatures` of at most 16 entries | malformed |
| 3. No unknown member; `schema` is text, and is `aviary-seal/v1` | malformed; wrong schema |
| 4. The other members in the order of the table `device_id`, `scope`, `run_id`, `head`, `seq`, `ts`, `policy`: type and value; `run_id` exactly for scope `run`; numbers in range | malformed |
| 5. For each signature in order: its form. Then: an unknown `alg`, or a key the verifier was not given, is passed over | malformed |
| 6. A signature of a known `alg` by a known key does not verify | bad signature. The whole seal fails, also when others are valid |
| 7. The valid signatures meet the **verifier's** policy: `hybrid` needs both algorithms, `pq` needs `ml-dsa-87` | policy not met |

A seal with only the classical signature fails both policies.

**The two limits.** An honest seal has about 7,000 bytes and two signatures. Every signature
covers the whole text, so a stranger's seal with a long text and many signatures would cost the square of
its size. Exactly 65,536 bytes and exactly 16 entries are allowed. A seal over a limit is the fault `seal`
like every other seal that fails, with the place it claims, and no signature of it is checked. A writer
makes no such seal. Steps 1 to 4 come before the first signature is checked.

Example of the signed part, made for this contract from the values of `seal(_:at:)` in
`LogVerifierTests.swift:65-74` over the chain of section 6.2. The tests make new keys each time; seals
with signatures to check are in the vectors.

```json
{"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","head":"sha384:c1976df0ef47158b2083d036c87ecc9c828b30a7baa0afa19ee49d3026554fd4eb1114d2620f25b452c75dc5411a045d","policy":"hybrid","run_id":"run_01HZ0000000000000000000000","schema":"aviary-seal/v1","scope":"run","seq":5,"ts":1766000000000000}
```

The full seal has the member `signatures` between `seq` and `ts`:

```
"signatures":[{"alg":"ml-dsa-87","key_id":"sha384:<96 hex>","sig":"<6,172 characters>"},{"alg":"ecdsa-p384-sha384","key_id":"sha384:<96 hex>","sig":"<about 140 characters>"}]
```

### 8.1 Sealing a live run at an interval

| | Mac | Cluster's core (**cluster only**) |
|---|---|---|
| When | With every heartbeat (`log.heartbeatSeconds`, 60 s unless set), at the run's end, before an export, on `aviary log reseal` | With every fifth heartbeat (5 minutes), at the run's end, before each send to an archive, before an export |
| What | The run's present head, and the head of the installation log. A head that is already sealed is not sealed again, except by `aviary log reseal`, which always seals | The same |
| First | The marks below. Then the records since the newest seal or the mark, whichever is older, are checked: bytes, links, numbers, and that this seal's record still gives its head. `aviary log reseal` checks the whole chain and every seal still there | The same |
| On a fault | No seal is made. At a heartbeat and at the end the daemon writes `seal-unavailable`. Before an export it goes on without a new seal; `aviary log reseal` reports the reason | No seal, and `seal-unavailable` |

The seal is written in the same transaction as the heartbeat and covers it. The interval is not in
any record. A verifier reads it from the times of the seals.

**The marks.** The check above starts from the newest seal that is still there. Who
can write the disk can take seals away, rewrite what follows the seal he leaves, and let the daemon sign
that. So the daemon keeps the newest sealed head (`head` and `seq`) of the installation log and of each
live run outside the data folder, in the Keychain (`daemon/aviaryd/Storage/SealMarks.swift`).

- **One item for each data folder** holds all of its marks: service `com.iraven.aviary.seal-mark`, with a
  suffix for a root that is not the real one, account `device_id`. It has at most 512 runs and
  131,072 bytes. A live run above the 512 is not sealed, and `seal-unavailable` says why.
- **Written after the seal.** The transaction of the seal is committed first. Then the mark moves in
  memory, and a queue of its own writes it. So a mark is never ahead of the log, and nothing that holds
  the database waits for the Keychain. The daemon reads the item once, when it starts.
- **Every seal is checked:** at a heartbeat, at the end, before an export, by `aviary log reseal`, and for a
  record that comes after the end. The record at the mark's `seq` must still give its `head`, by its
  bytes. Then the chain from the mark on is checked. If it does not hold, nothing is sealed, no run
  either when it is the mark of the installation log.
- **An ended run has no mark.** Its `run-head` entry holds its head, and the mark of the installation log
  covers that entry. Before a seal of such a run the record at `headSeq` must give `chainHead`, and the
  installation log must hold from the entry to its end. A run with no mark and no `run-head` is sealed
  for the first time only when all of the installation log holds.
- **A run that was taken away:** when a run has a mark, no row and no `tombstone`, the installation log is
  not sealed.
- **A delete** makes no seal. When the run did not hold its head any more, the entry `seal-unavailable` says
  so beside the `tombstone`, since the evidence goes with the delete.

**When the Keychain does not answer.** Records are always kept.

| Case | What happens |
|---|---|
| The item cannot be read (locked, refused, no answer within 20 s) | No keys are handed out and nothing is sealed. `seal-unavailable` names the status. The daemon asks again every minute, then seals what waited |
| The item cannot be written | Seals go on, each checked against the marks in memory. An entry `seal-unavailable` with no run says it once, and the write is tried again every minute |
| A stop after the seal and before the mark | The mark is older and still fits. The next seal moves it |
| A transaction that is rolled back | No mark moves |

No query can show a prompt.

**The first mark** is taken when the keys are loaded, the item is missing, and the installation log has no
entry `mark-made` and no entry `restore-accepted`: a new data folder, or the first start after an upgrade
from 0.5.4 to 0.11.1. The whole installation log and the heads of its seals are checked. If only a part
below the newest seal has a fault, the check starts at that seal, and the entry has `whole` = `false`.
Then the mark is stored, and the entry `mark-made` follows. **This moment trusts what is there:** what was
rewritten before it, with all links right, is not found. A run gets its mark with its next seal.

**A mark that is missing later** is not taken again. The log says that there was one, so the daemon
refuses, as for an older log. Who can also delete the item *and* cut the log back to before `mark-made`
gets a first mark, but not in silence: a new `mark-made` entry has the time of that moment, and the app
shows it under Settings, Data.

An honest restore of an older data folder is refused as well. That is right, because nobody can tell the
two apart. The way out is in section 15, "The marks".

A core needs the same in a Secret of its own.

**What a verifier may claim** from the last valid seal of a run, at `seq` N and time T:

- "Records 1 to N are the ones the holder of this key sealed." Nothing about records after N, and not
  that they are the ones first written.
- With a seal that somebody else has kept: "nothing up to N was changed, removed or put in since."
  To check a kept seal against a later export, add it to the file as a line `aviary-seal/v1`.
  A head that does not match gives the fault `seal`.
- Two valid seals with the same run and `seq` and different heads prove two histories. Either the log
  was rewritten, or an old backup was restored and went on.
- T is the sender's own word. It proves no time.
- Not: "nothing was changed since T", when the only seals are the ones in the log itself.
- Records after N of a live run are a warning, `unsealed-tail`. Of an ended run they are a fault.

## 9. The installation log

One chain for each sender (`InstallLog:59-91`). An entry has an `id` (1, 2, 3 without a gap)
and a body of canonical JSON. `hash` is as in section 3, over the body. `id`, `hash` and the copies of
the members below stand beside the body in the table and in an export.

| Member of every body | Value |
|---|---|
| `kind` | See below |
| `ts` | Time |
| `run_id` | When the entry is about a run |
| `prev_hash` | The hash of the entry before. A writer leaves it out of the first entry; a reader also accepts the zero hash there (`Verifier:544`) |

The column `prev_hash` of the first entry is `sha384:` and 96 zeros (`InstallLog:47`). Logs of the
preview 0.5.4 begin with entries whose bodies have no `prev_hash`. They are accepted only before the
first entry that has it; their link is the column.

| `kind` | Written | More members of the body |
|---|---|---|
| `run-head` | Once, when a run ends (`InstallLog:97-127`) | `runId`, `state`, `eventCount`, `ended` (whether an end marker is there), `startedAt` and `endedAt` when known, and a head claim |
| `tombstone` | When a run is deleted, in the same transaction (`daemon/aviaryd/Storage/RunDelete.swift:97-113`) | `runId`, `eventCount`, `authorisedBy` (the right, not a person), and a head claim. **Cluster only:** `said`, a digest that stands for who deleted the run and why: `sha384:` and the SHA-384 of the label `aviary-tombstone-said/v1` with a line feed, and then of the canonical object `{"actor", "reason", "salt"}` (`actor` of section 5; `salt` is 32 random bytes in base64). The object itself stays with the core and is not in the log, since an export of another run takes this entry along. Without the salt a name or a reason could be guessed |
| `key-made` | When a seal key is first used | `alg`, `key_id`, `public_key` (base64 of the raw key) |
| `key-retired` | Never: the kind is allowed, no code writes it | |
| `loss` | A loss that belongs to no run, or to a run that is gone | `what`, `count`, `fromTs`, `toTs`, `reason` |
| `seal-unavailable` | A seal could not be made | `reason` |
| `export` | After an export was written | `file_sha384`: `sha384:` and hex of the file |
| `mark-made` | The first mark was taken | `markHead`, `markSeq`, `whole` |
| `content-expired` | **Cluster only.** Files of an ended run were taken away because their time was over. The entry has no `run_id` | `run` (the id), `what` = `results` (results and saved states, after the days of the place) or `uploads` (at the end of the run), `files` and `bytes` (how many) |
| `results-removed` | **Cluster only.** Somebody had the results and the saved states of an ended run removed before their time. The records and the bodies stay. The entry has no `run_id` | `run` (the id), `authorisedBy` = `creator` (the one who created the run) or `deleterecords`, `said` (a digest that stands for who it was, made as in `tombstone`), `files` and `bytes` |
| `restore-accepted` | A person accepted an older state after a restore, one for each mark that did not fit | `newHead`, `newSeq`: where the chain ended (the zero hash and 0 when it had no record); `markHead`, `markSeq`: not there when the Keychain had no mark. **Cluster only:** the first entry of a new sender, with `previousSender`; the other members are about that sender's installation log |
| `policy` | The policy changed (`daemon/aviaryd/Storage/InstallLogPolicy.swift:47-70`) | `policy` = `active` with `id`, `version`, `source`, `sha384` (bare hex), and `fetchedAt` and `layers` as on the start marker (6.2); or `policy` = `none` |

A **head claim** is `chainHead` (a hash with `sha384:`) and `headSeq`, or `legacy` = `true` alone
(`EventChain:318-334`). None of the three: written before the claim existed, valid. Any other mix is a
fault.

The reading rules of section 2 hold for a body. A body with a member `schema` or `seq`
is not an entry and is the fault `install-log`: an event record has every other member an entry needs,
so without this rule the same bytes would be good in both places. No kind above has either member.

**Limits.** A body has no `device_id` and no `schema`. Only a seal of scope `install` ties the log to
its sender. A removed last entry is found only when an install seal names it. An actor in
`tombstone` and `export` would be useful; the Mac writes none, and on a cluster it comes
with the call that deletes.

Example, made for this contract from the values of `runHead` in `LogVerifierTests.swift:78-103`, and
the hash:

```json
{"eventCount":5,"kind":"run-head","runId":"run_01HZ0000000000000000000000","run_id":"run_01HZ0000000000000000000000","ts":1766000000000000}
```

```
sha384:8ae64730c9d5a8c2d952f02daa829aec6e72085eecdc5e09254715bd253a692f652a2a3e20fb845ada8c6e5b767b8027
```

The tombstone that follows it in the test at line 411:

```json
{"eventCount":5,"kind":"tombstone","prev_hash":"sha384:8ae64730c9d5a8c2d952f02daa829aec6e72085eecdc5e09254715bd253a692f652a2a3e20fb845ada8c6e5b767b8027","run_id":"run_01HZ0000000000000000000000","ts":1766000000000001}
```

## 10. The export file

See `Export:51-146`. One file, one run, JSON Lines: UTF-8, each line ends with one line feed
(`0x0A`). A reader also accepts a last line without one. There is no manifest file; line 1 is the manifest.

| Lines | Content |
|---|---|
| 1 | The header |
| next `records` lines | Each record's stored bytes, in `seq` order. Unchanged also when they are damaged |
| then | One line for each public key |
| then | The run's seals, oldest first; then the install seal that covers the run's entries |
| then | Installation entries: from the run's first entry to the entry that install seal names. Without such a seal, only the run's own entries |

| Line | Members |
|---|---|
| Header | `schema` = `aviary-export/v1`, `device_id`, `run_id`, `records` (count), `live`, `verified_at` (ISO 8601), `key_ids`. When it applies: `begins` (an object: `seq` from 2 on, `prev_hash`, and `heartbeat_seconds` when it is known), `damaged_records` (list of `seq`), `warning`, `faults` (list of `kind`, `detail`, `seq`, `install_id`) |
| Key | `schema` = `aviary-key/v1`, `alg`, `key_id`, `public_key` (base64) |
| Seal | `schema` = `aviary-seal/v1`, `bytes` (base64 of the canonical seal). The line has the same schema name as the seal in it, and is not the seal |
| Installation entry | `schema` = `aviary-install/v1`, `id`, `kind`, `ts`, `body` (base64 of the stored body), `hash`, `prev_hash`, `run_id` when it has one |
| A lost record | `{"schema":"aviary-missing/v1","seq":n}` in the place of a record whose bytes are gone, or hold a `0x0A`; only with `--force` |

- Only four things are hashed or signed: record lines, seal bytes, installation bodies and the key
  bytes behind a `key_id`. The other lines are plain JSON. Their order of members has no meaning, and
  two writers need not make them alike.
- The header is a claim. A reader uses `run_id`, `device_id` and `records`, and shows the rest. `live`
  never makes a check weaker: a file is always checked as an ended run.
- The export seals the run's head and the install head first. It refuses a live or faulty run unless
  forced (`cli/aviary/Run/RunExportCommand.swift:66-83`).
- The file's own SHA-384 goes into the installation log as `export`.
- An export holds no bodies, only their digests.
- **The installation entries can be about other runs:** their ids, states, times and event counts, and
  the policy. Whoever gets the file sees them.

**A run whose first records are gone.** Who keeps the logs of others may let the oldest records of a run
end. The header of such a file has `begins`: the `seq` of the first record in it, and the hash of the record
before that one. Its `warning` says in words that this is not the whole run. `begins` in any other form is a
failure of step 2 below. Section 11 says how such a file is checked. The Mac writes no such file and does not
know `begins`, so `aviary log verify` names the faults of a run with no beginning.

**A record that holds `0x0A`.** Records need not be canonical, so the stored bytes could
hold a line feed between two tokens and would become two lines. No writer makes this.
A reader refuses such a record, against a database too: `columns`, and `link` when it is not the first.

**Reading a file**, in this order (`Export:168-224`).
Each failure means "not an export file"; nothing is verified.

| Step | Message |
|---|---|
| 1. Split the bytes at `0x0A` into lines; empty lines are passed over. Nothing else ends a line: a `0x0D` belongs to the line. | |
| 2. Line 1 is an object with `schema`, `run_id`, `device_id` and a `records` that is a whole number (`3.0` is 3) of at least 0 | the first line is not an export header |
| 3. At least `records` more lines | the header counts N records and the file has fewer |
| 4. The next `records` lines are records. Their bytes are taken as they are | |
| 5. Every other line is an object with a text `schema` | a line after the records is not an export entry |
| 6. A key, seal or installation line has its members, with valid base64 | a key line (a seal line, an installation log line) is incomplete |
| 7. No other schema. Too small a `records` ends here. One that is too large by a few takes the next lines as records, and section 11 finds them | an unknown line |

The reader works on bytes and never repairs them; the header, key, seal and
installation lines follow the reading rules of section 2; base64 must encode back to the same text.
A line that is not a record may have at most 16 MiB.

A key line whose `key_id` is not the digest of its key, or whose `alg` is not known, is left out and
is no failure (`shared/AviaryKit/Sources/AviaryKit/XPC/LogSealTypes.swift:65-78`). The keys in a file
are the file's own claim. **A good result means nothing until a person has compared the key ids with
the sender's** (`aviary log keys`, the pinned fingerprint of a cluster) or given them with `--key`.

## 11. What a verifier checks

A verifier reports each class once, with the first place found and a count. The order of the steps is
the order of finding. It goes on after a fault, with one exception in step 1.

The installation log and its seals come first, because a tombstone may only count once the install seals are
known.

| Step | Checks |
|---|---|
| 1. Installation log | Ids, links, hash, copies in the body, the old form only at the start. In a whole log a gap in the ids ends this step (`Verifier:526`) |
| 2. Install seals | Each by section 8, and its head against the entry it names |
| 3. Records, one by one | The hash; `seq` is one more than the highest before it; the link; then `schema`, `run_id`, `device_id` and the other members; against a database also each column |
| 4. Run seals | Each by section 8; the run; the head; then the tail after the last valid seal |
| 5. Vanished runs | A `run-head` whose run is gone and has no `tombstone` |
| 6. Heads in the installation log | `run-head` against `tombstone`, for every run in it |
| 7. Heads of this run | `run-head` and `tombstone` against the record at `headSeq` and the kept seals |
| 8. Markers | Not for a `legacy` run |
| 9. Count | Fewer records than the `run-head` counts. Not for a `legacy` run |

**What counts in a file.** The lines of the installation log in a file can be made by anybody. So in a
file a `tombstone`, a `run-head` in steps 6, 7 and 9, and an entry `seal-unavailable` count only when a
valid install seal **reaches** them (in step 5 a `run-head` counts without a seal: it can only accuse):

- the seal's `seq` is the `id` of an entry in the file, and its head is the hash of that entry;
- from the entry in question to that entry every `id` is there, and every link is right.

The second condition matters. Ids that are not next to each other have no link to check, so a handmade
entry with a low `id` would otherwise pass as sealed. An honest export has all entries from the run's first one to the sealed one.

**Where the reach ends.** A link counts only when it stands in the body. The writer of the preview 0.5.4
put none there, so an entry with no `prev_hash` in its body ends the reach: it is reached itself, and
nothing below it is, unless another valid install seal names an entry further down.

**A file with no records.** With a tombstone that is reached it is valid: `ok` with 0 records. That
means: the run was deleted, and the installation log says when; nothing is known of what was in it. A
program shows this in words and never as a plain `ok`. Without such a tombstone it is `no-start`.

One case lies between. The tombstone is not reached, and from a reached entry with no `prev_hash` in
its body down to the tombstone every `id` is there, every entry is right in itself and has no
`prev_hash` in its body either, and every link beside a body fits. A run that the preview deleted looks
like that. So does a forgery by somebody who has such a log. The tombstone then counts, there is no
fault, and the warning `unproven-deletion` says that nothing proves it. A program says "deleted, not
proven", never `ok`, and for a file it ends with a status of its own (below). A log whose bodies have their links does not come here: only the entry 1 lacks one.

**A deletion in the whole log.** A tombstone counts there without a seal, because the next install seal
comes only after an honest deletion. Until a seal reaches it, it gives the warning `unproven-deletion`
with the `id` of the entry and the name of the run. A check of the installation log alone names every
such deletion.

**A member that is missing or of the wrong type.**

| Input | Answer |
|---|---|
| A member that section 4 marks "always" is missing or has another type (`seq` as `"5"`, `5.5`, 0 or below) | `columns`. For `seq` the record's position in the source stands for it in the other checks |
| `prev_hash` is there and is no text | `columns`; after the first record also `link` |
| `prev_hash` is missing after the first record | `link` |
| `heartbeatSeconds` on a start marker of the host is no whole number from 15 to 600 | `columns` |
| Any other optional member has the wrong type | No fault. A reader takes it as not there |
| `loss` with a trust other than `host` | `columns`, and not counted |
| `loss` of the host whose `attrs.what` is missing or no text | No fault. It is counted under the empty name `""` |
| A `lifecycle` record of the host with a text in `attrs.marker` and an origin other than `host.vm` | `columns`, and no marker |
| `ts`, `kind`, `run_id` or a head claim in an installation body has the wrong type, or a number has a fraction | `install-log`; for the head claim `chain-head` |
| `eventCount` in a `run-head` has the wrong type or a fraction | `install-log` |

A record gives `columns` once, for the first thing found.

**A record changed in a database.** The next record is checked against the **stored** hash, not against
the one the changed bytes give. So one change of the bytes gives one fault, `hash` at that record, and
no `link` at the next. A seal over that very record fails as well.

**A record without bytes.** It gives `hash`. The run is `legacy` only when no record has bytes, a hash or
a link.

**What proves that a run was running** (for `no-start`): a record of kind `lifecycle` and trust `host`
with `attrs.state` = `running` or `paused`, or a `start` or `heartbeat` marker. `sleep`, `wake` and `end`
prove nothing, because a run that failed while it started can have them.

| Fault | Means | Place | From a file |
|---|---|---|---|
| `hash` | The stored bytes do not give the stored hash, or a chained record has no bytes | The record | Never: a file has no stored hash. A changed record shows as `link` at the next record, or as `seal` |
| `link` | `prev_hash` is not the hash of the record before; the first record has one | The record whose link is wrong | yes |
| `seq` | A gap, a repeat, or fewer records than the `run-head` counts | The record after the gap, or the repeat; for the count the last record | yes |
| `columns` | The record cannot be read, names another run or device, lacks a member, or differs from the database | The record | yes |
| `schema` | `schema` is a text this verifier does not know, or not the schema of this log (section 4.6). "This version cannot judge it", not "changed". Nothing else in the record is judged but its hash, link and `seq`. The line `aviary-missing/v1` is no record and stays `columns` | The record | yes |
| `no-start` | It was running and has no start marker | The first record; none when there are no records | yes |
| `not-ended` | No end marker, and the run is not live | The last record | yes |
| `heartbeat-gap` | More time between two markers than the limit, with no `sleep` between them; exactly the limit is allowed. The limit is 150 s, or 2.5 times a longer interval (section 6.2). After an end marker the count starts new. For a live run the time from the last marker to now counts too, also after a new start marker that follows an end marker; while the end marker is the last one, nothing counts | The later marker; for a live run the last one | yes |
| `seal` | A seal fails, names another run, or its head is not the record at its `seq`. Also when its `device_id` is not the sender's, if the sender is known | The `seq` the seal claims; for an install seal the entry `id` it claims; none when the seal cannot be read | yes |
| `unsealed-tail` | Records after the last valid seal. A warning for a live run | The record after the last valid seal; 1 when there is none | yes, always a fault |
| `seal-unavailable` | The log says that a seal could not be made. An installation entry of this kind for the run takes the place of `unsealed-tail`, as a fault, also for a live run | The `system` record; from an entry the place of `unsealed-tail` | yes; from an entry only when a seal reaches it |
| `vanished` | See step 5 | The `run-head` entry | yes, for a run with no records |
| `install-log` | The chain of the installation log breaks, or an entry cannot be read | The entry; for a missing one the `id` it should have | yes |
| `unproven-deletion` | Only ever a warning. A `tombstone` that no valid install seal reaches, of a run with no records. See above | The `tombstone` | yes, only for the oldest form |
| `chain-head` | A head claim does not agree with the records, the other entry or a seal, or is half filled | Table below | yes |

A `seq` place and an entry `id` are two different things; a fault can have one, both or none.

| `chain-head` because | `seq` | Entry `id` |
|---|---|---|
| Half-filled claim | none | the entry |
| The tombstone's head is older than, or differs from, the one of the `run-head` | the tombstone's `headSeq` | the tombstone |
| One of the two says `legacy` and the other has a head | none | the one that says `legacy` |
| The head is not the record at `headSeq` | `headSeq` | none |
| `legacy` on a run with chained records | none | none |
| A kept seal disagrees with the head | the seal's `seq` | none |

Reported and never a fault: the number of `loss` records for each `what`, `legacy`, fail closed off.

A clock that is set forward by more than that limit while a run lives gives `heartbeat-gap`, also when the
clock was honestly corrected. A clock that is set back gives nothing.

**What a program that checks a log ends with.** The first row that fits.

| Status | When |
|---|---|
| 64 | The command line is wrong. Nothing was checked |
| 70 | A fault, other keys than the ones that were named, a file that cannot be read or is no export, or an answer that could not be printed |
| 65 | A file with no fault, and with a deletion that nothing proves (`unproven-deletion`), or with `begins`: only the file says that its first records ended, and somebody can have cut them off |
| 0 | None of these. A deletion that a seal proves is here too |

65 is neither good nor a fault. A check of the sender's own database ends with 0 and the warning instead:
there this is normal between an honest deletion and the next install seal.

**What a program prints.** A file is written by a stranger, and a database can be changed by
one. So no text from it may look like the program's own answer:

- Every text from it (the run, the sender, the `what` of a loss, the run in a warning, an unknown schema, a
  text of the header) stands in quotes and is cut after 64 code points, with ` and N more characters` after
  the quotes. A quote or a backslash in it gets a backslash in front. Characters of the categories Cc and
  Cf, U+2028 and U+2029 are escapes such as `\u{202E}`.
- The program says so when a `run_id` is not `run_` and a ULID.
- No line begins with such a text.
- Of a list (faults, losses, keys) the first 20 are printed, then the number of the others.
- **Of the keys of a file each id is listed once.** The keys that signed a valid seal of the file come first,
  marked `(signed a valid seal)`. The others come after them, marked `(signed no valid seal)`. Both parts keep
  the order of the file. Anybody can write more keys into a file, also many times, and they must not push away
  the ones that signed.
- What the header of a file claims beside the checked values is shown as a claim.
- **The last line is the result, always:** `Run `, the quoted run, a colon, and `FAILED`, `ok` with the
  reason to trust the keys, or `deleted, ...`. Where nobody has compared the keys of a file, the line says
  so, and says too when the file has more than 20 different keys, so that not all are shown. A check of
  several runs ends with one line for all of them.

A key id that is the digest of its key is no text of the file in this sense, and is printed in full.

Not checked, and to be said when asked: stored bodies against their digests; the form of ids; whether
`kind`, `origin`, `outcome` or `actor` make sense; whether times are true; canonical form of records.

**A run whose first records are gone.** A caller can say where the records begin: with the `seq` of the first
one, and the hash of the one before it. He has both from somewhere he trusts, or from the header of the file,
and then they are only a claim of the file.

- The first record must have that `seq` (else `seq`) and must name that hash (else `link`).
- A missing start marker is no fault. The time between two markers counts from the first record that is there,
  with the limit for the interval that is given beside the beginning, or with the least one.
- A seal, a `run-head` or a `tombstone` that names a record before the beginning is passed over: that record is
  not there to be hashed. One that names the record just before the first must have the given hash.
- Step 9 counts the records before the beginning as well.
- The verdict says from which record the run was checked, and a program says so in words. Such a run is never
  shown as a whole one, and a program that trusts a file without a person does not trust this one.
- With no such word from the caller nothing changes: `link`, `seq` and `no-start`, as for a run that somebody cut.

**An older verifier and a newer log.** New optional members, new attributes and new values pass. An
unknown `schema` fails and is named. An unknown line in an export makes it "not an export file". An
unknown member of a seal fails that seal. An older verifier accepts `heartbeatSeconds` and
ignores it: it keeps the limit of 150 s, so a run with an interval above 150 s has `heartbeat-gap` there
and none here. So: records grow by members, seals and files grow by a new
schema name.

## 12. The neutral envelope

An archive that receives logs from many senders can keep records of any schema without reading them. It needs
six values. For Aviary they are **inside** the hashed bytes, so the envelope is a view, not a wrapper. Nothing is put
around a record, and nothing new is hashed.

| Envelope | `aviary-event/v1` | `aviary-install/v1` (an installation entry) |
|---|---|---|
| Sender | `device_id` | Not in the body. The `device_id` of the install seal that reaches it |
| Stream | `run_id` | The fixed name `install` |
| Sequence | `seq` | The entry's `id`, not in the body. Fixed by the links and by the seal's `seq` |
| Previous hash | `prev_hash`; absent for sequence 1 | `prev_hash`; absent for sequence 1 |
| Schema name | `schema` | Not in the body. Fixed by the kind of the line |
| Body | The whole canonical record, byte for byte | The whole body, byte for byte |

Rules:

- The hash is section 3 for every schema.
- `go/record` holds a closed list of schemas. Each has one function that takes the six values out of
  the body. A receiver compares them with the values it was sent beside the body; a difference is
  refused. A schema that is not in the list is refused as unknown.
- Everything else belongs to the schema: markers, heartbeats, `loss`, trust, the actor. The checks of an
  archive are hash, link, sequence and seals.
- `odin-event/v1` has the six values at the same places as `aviary-event/v1`, and the same function.
- The function for `aviary-event/v1` refuses a `run_id` that is not `run_` and a ULID, and a
  `device_id` that is not a lower-case UUID. So a `run_id` can never be the name
  `install`. The verifier of section 11 does not check the form of ids.
- The function for `aviary-install/v1` refuses a body with a member `schema` or `seq`. So an
  event record cannot be sent as an installation entry.
- An installation entry that no seal reaches yet has no known sender. A receiver keeps it apart until
  one does, and never files it under a sender that was only claimed.

**The envelope changes no bytes.** The mapping reads five members that every record of a
chained run has, `prev_hash` from the second on. It adds none. The hash function has the bytes as its
only input. Applied to the fixture `canonical-event-v1-full.json` it gives sender
`0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10`, stream `run_01HZ0000000000000000000000`, sequence 4, previous
hash `sha384:7bff0ad1...`, schema `aviary-event/v1`, and as body the same 736 bytes. Their hash is
the one in the `.hash` file made before this contract.

### 12.1 The prefixes a key may sign

A signature is over a prefix and then canonical JSON. The prefix is a parameter from this closed list.

| Prefix | Signed by | Over | State |
|---|---|---|---|
| `aviary-seal/v1\n` | A Mac's daemon, a cluster's core | A seal without `signatures` | In use |
| `aviary-run-key/v1\n` | A cluster's core | The public key of the core's own connection (`use` = `core`) and an expiry. No run is in it. A statement about a run under this prefix is refused: it does not name the request | In use |
| `aviary-run-key/v2\n` | A cluster's core | A run's public keys with the keeper's number, an expiry, `request_digest` (the digest of the request that created the run) and `created_by` (who sent it) | In use |
| `forseti-policy/v1\n` | A policy server | A policy document | Reserved |
| `vor-receipt/v1\n` | An archive | A sealed head it accepted | Reserved |
| `aviary-key-change/v1\n` | A sender's old key | Its new keys | Reserved |

- Form: lower-case ASCII, `/v` and a number, one line feed. JSON begins with `{`, and no prefix is the
  beginning of another. So a message signed for one use is never a message of another use.
- The caller chooses the prefix from what it expects. It is never read from the data. The member
  `schema` of what was signed must equal the prefix without its line feed.
- The ML-DSA context stays empty for all of them. A context on one side alone makes every signature
  fail.
- The list grows only by a change of this contract. Reserved names say nothing yet about the content.

## 13. What an attacker can and cannot do unseen

**Who owns the program's machine** (root in the VM or pod):

| Can, unseen | Cannot |
|---|---|
| Lie in everything with trust `guest`, `guest-root` or `agent`, and in everything a record names in `fromGuest` | Write, change or remove a record: it has no way to the log |
| Do things inside the machine that nobody watches | Send network traffic that the host does not record |
| Put any text into recorded content. A reader must show it as text and take out control characters | Name an actor: only the host writes it |
| Make many records and large bodies | Turn its record off by that: the run is paused (Mac) or cut off (cluster) |

**Who can write the disk but has no seal keys** (a stolen backup that is put back, a foreign process).
What he does splits in two.

If he leaves the seals where they are, a changed, removed, added or reordered record up to the last
seal is found (`hash`, `link`, `seq`, `seal`), and so is a removed run whose `run-head` stays
(`vanished`) and a tombstone or `run-head` that disagrees with a kept seal (`chain-head`).

If he removes a run and adds a tombstone of his own after the last install seal, there is no fault. The
warning `unproven-deletion` names the run until the daemon seals the installation log again, which the
next end of a run does. After that the deletion looks like an honest one.

A record he adds after the last seal of an ended run is `unsealed-tail`. A late write of the daemon does
not sign it. `aviary log reseal` and an export do, because a person asked for them;
so do the heartbeat and the end of a run that is live.

**Without the keys he can also remove seals and rewrite everything after the last seal he leaves.** The log
alone does not show it, and with no seal left that is everything, back to record 1. Up to 0.11.1 the
daemon then signed the new history. Now the marks stop that, within the limits below.

Unseen by the log alone he can also:

- cut the log back to an earlier sealed state, seals and installation entries included;
- delete the whole folder;
- remove records after the end marker with the seals that cover them;
- make a run look `legacy` by taking its bytes, seals and entries;
- change a stored body. `aviary verify` does not read bodies; opening the body fails.

**With the marks of section 8.1** the daemon refuses to sign a history that does not hold
the newest sealed head. That finds a rewrite, a cut and an old copy put back, of the installation log
and of a live run, up to the mark; and of an ended run through its `run-head`. It does not find:

- what he changes after the newest mark, before the next seal;
- what he changed before the first mark was taken;
- records of an ended run after the one that its `run-head` names (a late loss, a note), when he takes
  their seals too;
- a folder that was deleted and begins again with a new `device_id`. Its old runs are gone, and only a
  person who knew them notices;
- a person who can also put back an older Keychain together with the older folder;
- a restore that a person on the Mac accepted. It is not hidden: an installation entry says so.

**Who also has the seal keys** (software as the same user or root on the Mac; an administrator of the
cluster) can rewrite everything, and the marks too. Only a seal, a receipt or an export that somebody
else holds shows it.

**Who changes an export file** without the keys:

| Does | Result |
|---|---|
| Changes, reorders, removes or adds a record before the last seal in the file | Found: `link`, `seq` or `seal` |
| Cuts the file back to an earlier seal | Found: `not-ended` |
| Takes away records after a sealed end marker | Not found |
| Takes away installation lines | Not found, but then nothing counts them either |
| Takes away all records and adds a tombstone of his own | Found with the rules of section 11: `no-start` |
| Signs the whole file again with keys of his own | Found only by comparing the key ids |

## 14. Where this file and another document differ

| Other document | What holds |
|---|---|
| ADR 0010: "every digest is written with its algorithm name" | In `blobs` and `attrs_blob` the member's name says it. `policy.sha384` is bare hex. `file_sha384` has the name in front as well |
| An export is an installation entry "so a run's `end` marker stays its last record" | A few records can follow the end marker; section 6.2 |

## 15. The tests, and the way out after a restore

The tests of the rules above, beside the vectors of section 16:

| Rules | Test files |
|---|---|
| The strict reader (section 2) | `StrictReaderTests.swift`, `CanonicalJSONTests.swift` in AviaryKit |
| Record and actor (sections 4 and 5) | `CanonicalEventTests.swift`, `EventActorTests.swift` in AviaryKit; `RunActorTests.swift` in Runs |
| Markers and seals of a run (sections 6 and 8) | `RunMarkerTests`, `RunSealTests` in Runs; `EventChainTests`, `SealHistoryTests` in Storage; `SealTests` in AviaryKit |
| The verifier (section 11) | `LogVerifierTests.swift`, `LogVerifierRuleTests.swift` in AviaryKit |
| The export file (section 10) | `LogExportRuleTests.swift`, `LogVerifyExportTests.swift` in the command line |
| The marks (section 8.1) | `SealMarksTests` in Storage, `KeychainSealMarkStoreTests` in Credentials, `LogMarksServiceTests` in the daemon, `LogMarksModelTests` in the app |

**Old logs.** Logs that the versions 0.5.4 and 0.11.1 wrote, with entries of the older form that has no
`prev_hash` in the body, are the fixtures `shared/AviaryKit/Tests/AviaryKitTests/Fixtures/log-v*`. The strict
reader takes every line, and every run keeps the verdict that the verifier of 0.11.1 gave it (`OldLogTests`).
Old honest runs with a heartbeat interval above 150 s keep the fault `heartbeat-gap`: their records do not name
the interval, and nobody can add it later.

### The marks

The daemon refuses to seal a log that does not hold the newest head it sealed (section 8.1). So a Mac whose
data folder was restored from a backup needs a way out.

**The way out after a restore:**

1. The daemon refuses to seal and says why: the log ends before the newest head it sealed. It writes
   `seal-unavailable` with that reason. `aviary log reseal` gives the same reason and says where to
   confirm. The command line cannot confirm it.
2. A person confirms on the Mac, in a dialog of the app (Settings, Data), that the older state is
   accepted. The dialog says what is lost: every record between the old state and the mark. Then the
   system asks for an administrator's name and password, as for a delete, and the daemon checks
   that authorisation. While the lock of ADR 0016 is open, a password given shortly before counts. Nothing else can answer it: not the program in a run, not an access request, not a
   rule or a policy. The daemon takes only what the person was shown; if the log changed since, it asks
   again.
3. The daemon appends an entry `restore-accepted` to the installation log, one for each mark that does
   not fit. It holds the old mark (`markHead`, `markSeq`) and the new head (`newHead`, `newSeq`), which
   is the head of that chain before the entry, and `run_id` when the mark is of a run.
4. The daemon seals the installation log and only then replaces the mark. After a stop in between, it
   asks again. An entry alone never replaces a mark, since whoever writes the disk could write one.

The runs that ended while the log was refused are sealed then. After a new start of the daemon in between
they need `aviary log reseal`.

**Limit.** Like the password for a delete, the dialog is a deliberate step for a person, not a
barrier against software that runs as the same user.

A verifier takes the entry as valid; one from before it does too, since it does not judge kinds. A reader
shows it: from there on the log goes on from an older state, and heads that others hold may disagree.
A core needs no dialog: it becomes a new sender.

## 16. The vectors

Made, in [tests/fixtures/record-vectors](../tests/fixtures/record-vectors/README.md); its
README says how each file is read. A vector is a file and an expected answer: the faults in the order
of finding, each with its class, first place and count, the warnings, the number of
losses for each `what`, and `sealed through`. The text of a detail is not compared. Where a row below
gives no count, the count is in the file. Both languages must give the same answer. Fixed test keys
sign them; the vectors hold signatures to check, never to compare with new ones.

**The base** is a whole export of an ended run of 8 records:

| `seq` | Record |
|---|---|
| 1 | Start marker, without `heartbeatSeconds` |
| 2, 4, 5, 7 | `net`, trust `host`. **N is record 5**, and its `summary` holds one U+FFFD |
| 3, 6 | Heartbeats, 60 s apart |
| 8 | End marker, `state` = `completed` |

- Two run seals, both `hybrid`: at `seq` 3 and at `seq` 8.
- The installation log has the entries 1 and 2 (`key-made`) and 3 (`run-head` with `eventCount` 8,
  `chainHead` and `headSeq` 8). The file holds entry 3 and one install seal over it.

"In place" means: one thing is changed in the finished file, and `records` in the header is made right.
"Rebuilt" means: later links, the seals, the `run-head` and the install seal are made again, so only
the named thing is wrong. Where a place is not given it is the one of section 11.

### 16.1 Canonical form and hash

| Vector | Expected |
|---|---|
| The two fixtures of section 4.5 | The same bytes and hashes |
| Names that sort differently by UTF-16 and by bytes (U+E000 and U+10000), given to the writer alone | UTF-16 order. A reader refuses them: not ASCII |
| Every character from U+0000 to U+001F, `"`, `\`, `/`, `<`, `&`, U+007F, U+2028, a character above U+FFFF | Escapes of section 2 |
| `0`, `-0`, `2.5`, `0.1`, `0.000001`, `1e-7`, `5e-324`, `-1`, 2^53, -2^53 | The forms of section 2 |
| 2^53 + 1 in digits, `1e16`, `1e400` | Refused |
| `9007199254740993.0`, `9007199254740992.5` | Accepted, as 2^53 |
| `null` as a value, `null` in an array | Refused |
| A name that is not ASCII; `é` as one and as two code points in one object | Refused |
| A name twice; twice through an escape; twice in an inner object | Refused |
| `01`, `+1`, `.5`, `1.`, `1e`, `--1`, `NaN` | Refused |
| `\u+123`, `\u12`, `\x41`, a lone high and a lone low surrogate | Refused |
| Bytes `FF`, `C0 80`, a surrogate as three bytes, a cut sequence, inside a string | Refused |
| A byte order mark in front; text after the value; a raw line feed in a string | Refused |
| U+FEFF as the first character of a string value | Accepted and kept |
| Depth 64; depth 65, the outer value counted as 1 | Accepted; refused |
| SHA-384 with and without the `0x00` byte of one record | Only the first is the hash |

### 16.2 Records the writer makes

| Vector | Expected |
|---|---|
| Every kind the daemon writes, one record each | Valid |
| `attrs` over the size: `attrs_blob`. Broken rules: `attrs_blob` with `attrs_form`. No store: `attrs_omitted` | Valid; bytes equal |
| `blobs` over the size: `blobs_blob`. Both cuts: `summary_cut`, `tool_use_id_cut` | Valid; bytes equal |
| Small `attrs` beside `blobs` over the size | Valid; `attrs_blob` and `blobs_blob` |
| One byte over the size, `summary` and `tool_use_id` longer than their limits | Valid; both cuts |
| Each form of a `blobs` entry, `fault` and `name` included | Valid |
| A record of 32,768 bytes; N of 32,769 bytes, rebuilt | Valid; `link` and `columns` at N |
| A `summary` that starts with U+FEFF | Valid |
| One record of each row of section 7, with `fromGuest` and `listOmitted`, and a `command` run with no agent event | Valid |
| `opened` whose `attrs` cannot be stored | The writer refuses the start |
| `argv` that is not UTF-8 | The call is refused |

No Swift code takes the last two decisions; they are for the first writer that has them.

### 16.3 Actor

| Vector | Expected |
|---|---|
| Each `kind` with each voucher that fits | Valid |
| No actor anywhere (an older log) | Valid |
| An unknown `kind`; an unknown voucher; an unknown member; `actor` as text; an actor in a record of trust `agent` | Valid |
| `null`, or a name twice, inside the `actor` of N, rebuilt | `link` and `columns` at N |
| An `id` with U+202E | Valid; shown as an escape |
| The `id` of an actor changed in place at N | `link` at N + 1 |

### 16.4 Chain

| Vector | Expected |
|---|---|
| The base | Valid, sealed through the last record |
| One letter of the `summary` of N changed, in place | `link` at N + 1 |
| One letter of the `summary` of the last record changed, in place | `seal` at 8, `unsealed-tail` at 4, `chain-head` at 8 |
| Members of N reordered, in place | `link` at N + 1 |
| Members of N reordered, rebuilt | Valid: the form is not checked, section 2 |
| A name twice in N, rebuilt | `link` at N, `columns` at N |
| Another number form in N (`1.0e1` for 10), rebuilt | Valid |
| An invalid byte (`FF`) in N, in place, over the U+FFFD | `link` and `columns` at N, `link` counted 2 |
| A raw `0x0A` between two tokens of N, checked against the database, rebuilt | `link` and `columns` at N, as for every record that cannot be read |
| `seq` of N missing; `"5"`; `5.5`, rebuilt | `columns` at N, and no other fault |
| `ts`, `kind`, `trust`, `event_id` of N missing, one at a time, rebuilt | `columns` at N |
| The first record with `prev_hash` = `5`, rebuilt | `columns` at 1 |
| N with `prev_hash` = `5`, rebuilt | `link` and `columns` at N |
| N removed, in place | `seq` at 6, counted 2 with the `run-head`'s count; `link` at 6 |
| N left out and `seq` going from 4 to 6, rebuilt, without a `loss` record | `seq` at 6 |
| The same gap with a `loss` record in front of it | `seq` after the gap, and one loss reported |
| A `loss` record and no gap | Valid, one loss reported |
| A `loss` record with trust `guest` as N, rebuilt | `columns` at N, no loss reported |
| N twice, in place | `seq` and `link` at 5 |
| N and N + 1 exchanged, in place | `seq` at 6, counted 2; `link` at 6, counted 3 |
| The first record with a `prev_hash`; the second without one, rebuilt | `link` at 1; `link` at 2 |
| N of another run; of another device, rebuilt | `columns` at N |
| `aviary-event/v2` at N, rebuilt | `schema` at N |
| A record that is an array, or not JSON, rebuilt | `link` and `columns` at N |
| The bytes of N changed in a database, its stored hash not | `hash` at N, and nothing else |
| No record has bytes, a hash or a link | Valid, `legacy` |
| The same, and N still has its hash; N still has its `prev_hash` | `hash` at 1, counted 8; `unsealed-tail` at 1; `not-ended` at 8 |

### 16.5 Markers

| Vector | Expected |
|---|---|
| Record 1 is no marker; record 8 is no marker, rebuilt | `no-start` at 1; `not-ended` at 8 |
| Two start markers, sealed | Valid, section 6.2 |
| The start marker with the origin `host.gateway`; the heartbeat at 3 with it | `columns` and `no-start` at 1; `columns` at 3 |
| N is a `lifecycle` record of the origin `host.gateway` with no marker | Valid |
| N is a `loss` with no `what` | Valid, one loss reported under `""` |
| A record after the end marker, sealed; not sealed | Valid; `unsealed-tail` at 9 |
| Failed before it ran: an end marker and no start marker | Valid |
| 150 s and 150 s + 1 microsecond between markers, no `heartbeatSeconds` | Valid; `heartbeat-gap` |
| The same two with `heartbeatSeconds` = 15; = 60 | The same answers |
| `heartbeatSeconds` = 600: 1,500 s; 1,500 s + 1 microsecond | Valid; `heartbeat-gap` |
| `heartbeatSeconds` = 61: 152.5 s; 152.5 s + 1 microsecond | Valid; `heartbeat-gap` |
| Heartbeats 600 s apart and no `heartbeatSeconds` (an older log) | `heartbeat-gap` |
| `heartbeatSeconds` = `"60"`; 60.5; 14; 601, rebuilt | `columns` at 1 |
| `heartbeatSeconds` = 15 and = 600, both accepted; on a start marker with trust `guest` | Valid; ignored, and `no-start` at 1 |
| A long gap after `sleep` | Valid |
| A start marker with trust `guest` | `no-start` at 1 |
| A crash while starting: `system` records, no marker at all | `not-ended`, no `no-start` |
| A live run, last marker 150 s before now; 150 s and 1 microsecond | Valid; `heartbeat-gap` at that marker |
| A live run with records after its last seal | Valid, with the warning `unsealed-tail` |
| A live run with an end marker and no new start marker, an hour later | Valid |
| A live run with a new start marker after its end, last marker 150 s before now; 150 s and 1 microsecond | Valid; `heartbeat-gap` at that marker |
| The clock set forward by 200 s between two heartbeats | `heartbeat-gap` |
| After a crash: `batch` loss, no end marker | `not-ended`, one loss reported |
| `failClosed` = `false`; `sealUnavailable` = `true` | Valid with a note; `seal-unavailable` |

### 16.6 Seals

| Vector | Expected |
|---|---|
| Both signatures; policy `hybrid` and `pq` | Valid |
| Only ML-DSA-87 | `hybrid`: `seal`; `pq`: valid |
| Only ECDSA; no signature at all | `seal` for both |
| The seal says `pq`, the verifier wants `hybrid`, only ML-DSA-87 is there | `seal` |
| One bit changed in a signature; in `ts` | `seal` |
| The two signatures exchanged between their entries; the signatures of the seal at 3 in the seal at 8 | `seal` |
| Seal of another run with the same keys | `seal` |
| Seal of another device over the right head, same keys | `seal` |
| Right `seq` with the head of N; right head with another `seq` | `seal` |
| Signed with `vor-receipt/v1\n`; with no prefix; with `aviary-seal/v1` and no line feed; with an ML-DSA context | `seal` |
| Seal not in canonical form; an unknown member that both signatures cover; a name twice; `aviary-seal/v2`; `run_id` with scope `install` | `seal` |
| `sig` in base64 without padding, or with set spare bits; a line feed inside it | `seal` |
| An ECDSA signature in loose DER: a long form of a length; needless zero bytes; r or s of 0; a byte after it | `seal` |
| A seal line whose bytes are not JSON | `seal` with no place |
| An unknown `alg` beside two valid signatures; a third signature by an unknown key | Valid |
| Two `ml-dsa-87` entries by two known keys, one invalid | `seal` |
| Only the seal at 3 | `unsealed-tail` at 4 |
| A seal of 65,536 bytes; of 65,537 bytes, both signed | Valid; `seal` |
| 16 entries in `signatures`; 17 entries, two of each valid | Valid; `seal` |

The failing seal is the one at `seq` 8. So each row with `seal` also gives `unsealed-tail` at 4.
The place of `seal` is 8, unless section 11 gives another: the `seq` a seal claims when that is not 8,
the entry 8 for a seal that claims the scope `install`, and none for one that the strict reader refuses.

### 16.7 Installation log

| Vector | Expected |
|---|---|
| Every kind of section 9 (`mark-made` and `restore-accepted` on); a log that starts with entries of the old form | Valid |
| An old-form entry after a new one; a body changed; a copy that differs from the body | `install-log` |
| `chainHead` without `headSeq`; `legacy` on a chained run; a head that is not the record at `headSeq` | `chain-head` |
| A tombstone with an older head than the `run-head`; with a head that disagrees with a kept seal | `chain-head` |
| `run-head` counts more records than there are, under a valid install seal; the same with no install seal | `seq`; no fault from it |
| The whole log, a run with no records and its two run seals: with a tombstone; without one | Valid; `seal` at 3 (the run's seals have no record) and `vanished` at the `run-head` |
| The whole log, the run deleted, and the last install seal below the tombstone | Valid, with the warning `unproven-deletion` at the tombstone |
| A file of a run that the preview deleted: no body has its link, the install seal is over the entry after the tombstone | The same |
| A file of a deleted run: no records, `run-head` 3, tombstone 4, install seal over 4 | Valid, 0 records, "deleted" |
| The same without the install seal | `no-start`, `seal` at 3 (the run's seals have no record), `vanished` at entry 3 |
| **The emptied export:** the base with no records and no seals, and entry 3 replaced by a handmade tombstone | `no-start` |
| The same with the two run seals kept | `no-start`, `seal` at 3 |
| The base with no records and no run seals, entry 3 and its seal kept, and a handmade tombstone with the `id` 1 | `no-start`, `vanished` at entry 3 |
| Handmade tombstone with the `id` 2 beside entry 3 | As before, and `install-log` at entry 3 |
| `seal-unavailable` for the run as entry 4 and a record 9 no seal covers: entry reached by an install seal; not reached | `seal-unavailable` at 9; `unsealed-tail` at 9 |
| An event record of kind `loss` as the body of an entry | `install-log` |
| A body with a name twice; with `eventCount` = 7.5 | `install-log` |
| The first body with the zero hash as `prev_hash` | Valid |
| A `run-head` of an earlier record than the last | Valid |

### 16.8 Export files

| Vector | Expected |
|---|---|
| A whole export written by the Swift code | Valid |
| The file cut in the middle of a record; after a record, header unchanged | Not an export file |
| Cut after a record under a heartbeat seal, `records` corrected, later seals and the installation lines removed | `not-ended` |
| The same with `live` set to `true` | `not-ended`: the header does not help |
| `records` too small; larger than the number of lines; negative; as text | Not an export file |
| `records` = 9, so that the first key line is read as a record | `seal` at entry 3, counted 3; `link` and `schema` at 9; `unsealed-tail` at 1 |
| No header; `aviary-export/v2`; an unknown line after the records | Not an export file |
| No key lines; a key line whose `key_id` is of another key | `seal` at entry 3, counted 3; `unsealed-tail` at 1 |
| All records and seals made again with other keys that are in the file | Valid, and the key ids differ from the expected ones: the program must end with a failure when they were given |
| The same with the two key lines of the sender ten times before the other ones | Valid, with four key ids. The two other keys signed, so they are listed first |
| `aviary-missing/v1` in place of N | `columns` at N, `link` at N, counted 2 |
| Lines ending in `0D 0A` | The records end in `0D`, so every hash differs: `link` at 2, `seal` at 3, `unsealed-tail` at 1, `chain-head` at 8 |
| A raw `0x0A` between two tokens of N | Two lines, so the counts do not fit: not an export file |
| The last line without a line feed | Valid |
| `records` as `8.0`; as `8.5` | Valid; not an export file |
| Empty lines between lines | Valid |
| A header with `schema` twice | Not an export file |
| A header with an empty `run_id` and 0 records, and nothing else; the same with the two key lines of the sender | `no-start` |

### 16.9 Envelope

No Swift code makes an envelope, so these answers come from section 12 alone.

| Vector | Expected |
|---|---|
| The six values of a record; of the first record; of an installation entry | Section 12 |
| A record sent with another sender, stream, sequence or previous hash beside it | Refused |
| An unknown schema; a prefix that is not in the list | Refused as unknown |
| A record with the `run_id` `install`; with a `device_id` in capitals | Refused |
| An event record sent as an installation body | Refused |
| An installation entry that no seal reaches | No sender; kept apart |

### 16.10 The schema of a service and the origin `runtime`

The Go code writes these, into [`record-vectors-go/`](../tests/fixtures/record-vectors-go/README.md), since no Swift code writes
such a record. `older.json` has the answers of a verifier of 1.0, and the Swift tests compare with it.

| Vector | 1.1 | 1.0 |
|---|---|---|
| A log of a service; one with two relayed records | No fault; `relayed` 2 | `schema`, and no end marker |
| A record of a service was changed; taken away | `link`; `seq`, `link` | The same after `schema` |
| The last record of a service was taken away; is behind the seal | `seal`, `unsealed-tail`; `unsealed-tail` | The same after `schema` |
| Trust `host`; a relayed record without `source_id` | `columns` | `schema` |
| An event of a run among the ones of a service; one of a service among the ones of a run | `schema` at it | `schema` |
| A runtime reports | No fault | No fault |
| A runtime writes the end marker; the start marker; a loss | `not-ended`; `no-start`; `columns`, and no loss is counted | The same |
| An origin that no version knows | No fault; a writer refuses it | No fault |
| A run from record 3 on, and the header says so | No fault; checked from record 3 | `link`, `seq`, `no-start` |
| The same with another hash; with one record less than it says | `link`; `seq`, `link` | The same as above |
| The same, and the header does not say so | `seq`, `link`, `no-start` | The same |
