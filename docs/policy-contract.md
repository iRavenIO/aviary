# The policy contract

This file fixes what a policy document means: which files are valid, how a policy and the levels
fold into the settings of a run, which keys are locked, and which changes the gate refuses. A
program in any language that follows it gives the same answers. The daemon on a Mac does this today,
in Swift. The Go module [`go/policy`](../go/policy/README.md) follows it too.

How to write a policy: [policy.md](policy.md). Why it is what it is:
[ADR 0011](adr/0011-policy-document.md). Where this file and an older text differ, this file holds;
section 9 lists the differences.

**Status.** Everything here is the Swift code as it is. The merge of several
policies is not in this file: [ADR 0014](adr/0014-policy-merge.md) has its rules, and `go/policy` does
it.

## 1. Terms

- **Key**: a path of steps such as `run.vm.cpus`. `*` in the key table stands for any one step.
- **Level**: a set of values with one source. The order is in section 4.
- **Class**: `policy` (a policy may name the key), `preference` (the person's own; a policy may not)
  or none (names and structure). The class, the list rule and the levels of each key are in the
  schemas and in `keys.json` of the vectors.
- **List rule** of a key that holds a list: `add`, `ceiling` or `replace`.
- **Texts** are equal when they are the same under canonical equivalence of Unicode: `é` as one
  character and as `e` with a mark are one text, also as a name of a member. A program that compares
  bytes must bring both to one normal form first. No text is trimmed, and case counts, but for hosts.
- **Numbers** are compared as 64-bit floating point: `4` and `4.0` are equal. `"4"` is a text and
  equals neither.

The words of a message are not part of the contract. The step and the keys of a refusal are.

## 2. The document

A document goes through three steps. The first step that finds a fault ends the reading, and every
fault of that step is reported.

| Step | What it checks |
|---|---|
| `yaml` | At most 1,048,576 bytes. UTF-8, without half surrogates and overlong forms; one byte order mark in front is skipped. One document in YAML 1.2, core schema. No anchor, no alias, no tag of its own, no key twice in one map, no key that is a list or a map, at most 64 levels. A number is at most 2^53 in size |
| `schema` | The schema of the kind `Policy`: `schema` 1, `kind` `Policy`, `id` (`[a-z0-9-]`, 1 to 63), `version` (a whole number from 1), and at most `force`, `defaults` and `allow`. Both value sections have the types, words and ranges of the Global and the Project file. Unknown members are refused |
| `meaning` | The rules below |

The core schema makes `yes`, `on` and `off` texts, `010` ten and `0x10` sixteen. A whole number may
be written `3.0`.

A fault is named by its key path in the file, such as `force.run.profile`. A missing member is named
by the map that lacks it, so a missing `id` has the empty path. In the `yaml` step only a repeated
key, a tag, a key that is no text and a number have a path; the others have the empty path. A step
with a dot in it is written `["run.vm.cpus"]` there. In the `meaning` step a limit is written plainly,
`allow.run.vm.cpus`.

Rules of the `meaning` step:

1. `force` and `defaults` name keys of class `policy` only. The walk goes down through maps whose key
   has no class. It ends with a fault at a key of class `preference`, and at a key without a class
   that holds an empty map or no map.
2. The `run` section of one agent (`agents.<id>.run`) is not a policy's. A policy names `run.*`.
3. Each member of `allow` is a key path, its steps between dots, none empty, of class `policy`. A
   step may be `*` where the table has one.
4. A key is in `force` or in `allow`, never in both. `*` equals every step on either side.
5. A member of `allow` has one of the three forms below.
6. A value in `defaults` that has a limit must be inside it, each entry of a list for patterns.
7. A value in `force` is one a run of this version can start with (the list below).

A Mac refuses these values by rule 7. The rules are those of a Global file, and for
`image` those of a Project file:

| Key | Refused |
|---|---|
| `run.guest.user` | Every user but `agent` |
| `run.profile` | `full-access` |
| `run.changes.apply`, `run.changes.review` | `automatic`; `turn-end` |
| `run.changes.limits` | Any member |
| `run.network.quic`, `run.network.registry.installScripts` | `true`; `false` |
| `run.network.registry.cooldownDays` | Above 0 |
| `run.agent.importSettings`, `security.canaries`, `security.pauseOnCanary` | `true` |
| `agents.<id>.enabled` | `true` for an agent that Aviary does not bring; it brings `claude-code` and `codex` |
| `image.base`, `image.users` | Every base but `ubuntu-24.04`; a list with an entry |
| `run.network.allow`, `image.build.network.allow` | A rule with `protocol: tcp`. A `host` that is no lowercase host name, or `*.` and one of two labels or more; an address, `localhost`, a name below it, and a last label that reads as a number are none. An `id` or `credential` of more than 64 characters, an `id` that begins with `mac-loopback-`. A `name` of more than 128 characters. A method but GET, HEAD, POST, PUT, PATCH, DELETE and OPTIONS, or more than 16. More than 64 paths, or one of more than 1,024 bytes. A `maxRequestBytes` above 1 GiB |
| `image.build.network.allow` | A rule with a `credential` or a `schema` |
| `image.build.network.mode` | Every mode but `allowlist` |
| `run.network.tlsPassthrough` | `*.` and one label, such as `*.com`. The host of a rule of the same section that has a credential, a schema, methods, paths, `websocket: true` or a `maxRequestBytes` other than 1048576: the fault is at the `host` of the rule |
| `run.network.allowPrivate` | A text that is no address range, or a range outside `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10` and `fc00::/7` |
| `run.network.blockAddresses` | More than 256 entries. An entry that is no IPv4 or IPv6 address or range, that has a zone or a leading zero in a part, or that covers a part of `::ffff:0:0/96` with something outside it |
| `run.network.blockCountries` | More than 250 entries. A code that is not in the country table of Aviary; `ZZ` is not. The codes are `countries` in `daemon/aviaryd/Config/Policy/PolicyNetworkChecks.swift` |
| `run.filesystem.volumes` | More than 8 entries, a path of more than 1,024 bytes, one folder twice, a folder inside another one |
| `run.ports` | More than 16 entries, a port that is not 1 to 65535 or has a leading zero, a port of the Mac below 1024 or used twice. In `3000` and in `8080:3000` the first number is the port of the Mac |
| `run.agent.mcp.allow`, `mcp.servers`, `mcp.servers.*.hosts` | More than 32 entries |

A warning is no fault. The policy is valid, its answers do not change, and the program names the key:

- A value in `defaults` that the table above refuses. A level may set another value, so the policy
  stays in force. A run whose folded settings still hold the preset does not start, and the refusal
  names the policy and the key, such as `defaults.run.guest.user`. A preset in `image.build` stops the
  build of an image instead, not a run.
- `run.changes.apply` beside `direct`, and `run.network.quic` beside a mode other than `open`.
- `vm.freeSpaceStartGB` below `vm.freeSpacePauseGB`; one that is not written counts as 5 or 2.
- Two rules of one list with the same `id`: the later one holds.
- A value in `allow` that the key does not take, also when no other value is left. The limit still
  refuses every value outside it, so `run.env: [none]` bars the key, and runs without it start.
- A limit whose values the key takes and rule 7 refuses, all of them, such as `run.guest.user: [root]`.
  Not checked for a key with `*`.
- The bound of a range that a refused key falls back to, when the key does not take it.
- A limit that can make a value looser. The key has an order (section 7), and nothing in `defaults` names it. The value that stands in is the
  built-in one when the limit allows it, else the first allowed one. The warning comes when the limit has a stricter value than that
  one, and a stricter one is outside too: `run.network.mode: [open, blocked]` turns `allowlist` into `open`. A range has a
  stricter value outside when it is closed on the strict side, such as `vm.freeSpaceStartGB: {max: 50}`. Each document is
  looked at by itself, also before a merge.

| Form | Written as | For |
|---|---|---|
| Values | A list with one entry or more; no list, map or null in it | A key that holds no list. A value the key does not take is a warning |
| Range | A map with `min`, `max` or both, numbers, `min` not above `max` | A key that holds a number |
| Patterns | A list of texts, none empty, or a map with the one member `hosts`, `paths` or `names` that holds this list. The list may be empty: then no entry is allowed | A list of rule `ceiling`, and `access.kinds`, `access.answers` and `run.agent.args` |

A file that exists and has a fault stops every new run. It is never read as "no policy". For every
other question the last valid policy read since the program started stays in force. With
none, every feature is off, no kind or answer of an access request is allowed, and no change is saved.
A file that was removed is no policy.

A run records the `id`, the `version`, the source and the SHA-384 of the exact bytes of the file, with a
byte order mark when it has one, in 96 lower case hexadecimal digits.

## 3. When a value is inside a limit

- **Values**: the value equals one of them. A list and a map never do.
- **Range**: the value is a finite number, not below `min` and not above `max`.
- **Patterns**: they judge each entry of a list, by its text: a text itself, a whole number in
  decimal digits, the member `host` of a map. An entry with none of these is outside.

| Pattern | Matches |
|---|---|
| `*` | Every text but the empty one |
| `*.d` | A name that ends in `.d` with something in front, at any depth. Not `d`, not `.d`, not `x..d`. `d` may not be empty or hold a `*` |
| A text that begins and ends with `/` | A path below that folder, not the folder itself. The path has no step `.` or `..` and no empty step but one at the end |
| Anything else | The same text |

Letter case is ignored in `run.network.allow`, `run.network.tlsPassthrough` and
`mcp.servers.*.hosts`: both sides go through the lower case mapping of Unicode, with no language. So
the Kelvin sign equals `k`, and the capital İ does not equal `i`. A combining mark behind a pattern's
last character belongs to that character, so `/U/` does not match `/U/` followed by a mark.

**Which limit holds for a key**: the one written for exactly that path, else the first one in the file
whose `*` fits.

## 4. The fold

| Order | Level | From |
|---|---|---|
| 1 | `default` | The built-in values |
| 2 | `policyDefault` | `defaults` of the policy |
| 3 | `global` | The Global file |
| 4 | `agent` | An Agent file |
| 5 | `project` | The Project file |
| 6 | `projectAgent` | `agents.<id>.run` in the Project file, as `run` |
| 7 | `run` | The flags or the form of one run |
| 8 | `policy` | `force` of the policy |

The levels fold in this order whatever order they come in. Only the document feeds levels 2 and 8:
an input that claims one of them is refused whole.

1. Maps merge member by member. A value takes the place of the value below it.
2. `run.profile` first sets the four keys `run.filesystem.mode`, `run.network.mode`,
   `run.guest.user` and `run.changes.apply` at its own level (not the last one for `direct` and
   `full-access`). A key written beside it at the same level then wins.
3. A level may set only the keys the schema gives it (`levels`). Levels 1, 2 and 8 may set all.
4. Lists of the union kind add up over the levels, and an entry that is there already adds nothing:
   `run.network.allow`, `.deny`, `.tlsPassthrough`, `.allowPrivate`, `.blockAddresses`, `.disable`,
   `run.changes.protected` and `run.security.exclude`. In `run.network.allow` an entry with the same
   `id` takes the place of the earlier one. `run.security.exclude` always exists and starts with the
   built-in patterns. Every other list is one value: the highest level wins.
5. A forced list of rule `add` or `ceiling` joins the list below it, whichever kind it is. A forced
   list of rule `replace` is the list.
6. After all levels, each `id` in `run.network.disable` takes the rule with that id away. A forced
   rule and a rule of the agent's definition stay, and the id is reported.
7. A value and a map cannot take each other's place: the later one is refused. In the level `policy`
   it takes the place, and the lower one is refused.

**Limits.** A value outside its limit is left out at every level, the built-in one too, and reported;
the value of the next lower level holds. Of a list under patterns only the entries outside are left
out. When a key with values or a range was refused and nothing is left for it, the fold runs once more
with the first allowed value in `defaults`: the first of the values, `min`, or `max` when there is no
`min`. A limit nobody ran into sets nothing. A profile outside its limit sets none of its keys. An
allowed profile does not set a key past that key's own limit. After a fold, a key that a limit refused a
value for has a value, and it lies inside the limit of every document. A value that only a profile
gives, forced or not, keeps the limit of its key; a value that `force` names for the key is as written.

**The agent's ways around.** When the policy forces or limits the model, the effort, `skipPermissions`,
the hook set or the way to sign in, levels 3 to 7 may set no argument in `run.agent.args` but those
its limit lists, and no variable in `run.env` whose name starts with `ANTHROPIC_`, `CLAUDE_`,
`CODEX_` or `OPENAI_`. The arguments of a run flag are held to the same list.

**What comes out**: the settings; for each value the level it came from (a union list also for each
entry); what was refused, with its level and whether the policy did it; the rules taken away; the ids
that took nothing away. An entry equal to a forced one belongs to the policy.

## 5. Locks

A value of the level `policy` is locked in the result of the fold. Before a fold, a program may ask
what the policy says about a key:

- **Locked**: the policy forces it, or forces a profile that sets it, and the key is not a list of rule
  `add` or `ceiling`. A person may still add to those.
- **Limits**: the values as texts, or the whole numbers inside the range. Patterns are not shown.
- Nothing, when the policy neither forces nor presets the key, nor limits it by values or a range.

## 6. The gate

Every change to a living run and every write of a settings file is asked for first. A refused change
changes nothing. The policy is the one the living run started under, else the one in force now. Without
a policy everything passes, but the write of a policy file.

| Question | Refused when |
|---|---|
| Set a key | It is forced to another value, by itself or by a forced profile; a stricter value is another value. Or it is outside its limit. Or one of both holds for a key below it. A forced list that adds never refuses. Null is a value |
| Take a key out | Never |
| Write a file | As above for each key; `agents.<id>.run` is read as `run` too |
| Add a network rule | The mode is forced to `blocked`, or the host is outside the patterns of `run.network.allow` |
| Take a network rule away | The policy forces a rule with that id |
| Add an entry to a list | The policy forces the list and its rule is not `add` or `ceiling`, or the entry is outside the patterns |
| Write the file of a policy | Always, with a policy or without: the same path in any letter case, or the same file name in any folder |
| Use a feature | `features.<name>` is forced off, or `true` is outside its limit, or the folded settings have `false`. A preset counts only through the folded settings |
| A kind or an answer of an access request | It is not in the folded list (without one, in the forced list), or outside the patterns. `deny` is always an answer |

A refusal of the first six names the policy and the key. For an entry of a list that is set, the key
has its place: `run.ports[1]`.

## 7. The key table

Each key of class `policy` has three facts. They stand in `schemas/` beside the key
as `x-aviary-applies`, `x-aviary-part` and `x-aviary-order`, with the reason in `x-aviary-order-why`.
The generator stops when one is missing. No fold, lock or gate reads them on a Mac.

**Applies** is where the key has a meaning. A key that is forced in a place where it has none is
reported there, so nobody takes it for enforced. The value is kept.

**Part** is `run` for a key of every run and `agent` for a key that only an agent's run has. A run of
a plain command folds no `agent` key.

**Stricter first** says which of two values of the key is the stricter one:

| Order | The stricter value is |
|---|---|
| The lower, the higher | That number. A size (`8 GB`, `512 MB`) is compared by its bytes: 1 GB is 1024 MB |
| More entries | The list that holds every entry of the other one. For two lists that both have entries of their own, the list of all entries is stricter than either |
| Fewer entries | The list whose entries are all in the other one. For two lists that both have entries of their own, the list of the common entries |
| A chain | The one that stands first. Two values that stand in no chain together have no order |
| No order | None is known to be stricter |

Entries are compared whole. Equal values need no order. A key has an order only when this version
enforces it. A key with one allowed value, a name, a free text and a key nobody reads have none.

An order is between two values of one key and no more. `run.profile` sets four other keys, so a
program that compares two policies compares those keys, with the ones written beside the profile.

A key that is not written compares as the value that holds when nothing is written. These values are
`unwritten` in `orders.json` of the vectors. Three kinds have no such value, `null` there:

| Key | Not written means |
|---|---|
| `run.agent.mcp.allow` | Every server is loaded: the most open. An empty list loads none: the strictest |
| `run.maxMinutes`, `run.maxModelCalls` | No limit: the most open |
| `run.vm.cpus`, `run.vm.memory` | The size of the VM profile. Without that size the two cannot be compared |

This is for comparing with nothing written. In a merge, a policy that does not name a key has no say, and
the value or limit of the other one holds, also when it is less strict than the built-in value.

<!-- Made by `make vectors-write` from the schemas. Do not edit by hand. -->

| Key | Applies | Part | Stricter first | Why |
|---|---|---|---|---|
| `access.answerTimeoutSeconds` | Both | run | The lower | An unanswered request ends as denied, sooner with less time. |
| `access.answers` | Both | run | Fewer entries | An answer that is not listed is not offered and is refused. |
| `access.kinds` | Both | run | Fewer entries | A kind that is not listed is denied at once. |
| `agents.*.enabled` | Both | agent | `false`, `true` | Off: the agent starts no run. |
| `app.unlockMinutes` | Mac | run | The lower | The password is asked for again sooner. |
| `desktop.idleMinutes` | Mac | agent | The lower | An idle Desktop run ends sooner. |
| `failClosed` | Both | run | `true`, `false` | On: a run is paused until a person resumes it when its log fails. |
| `features.browser` | Mac | agent | `false`, `true` | Off refuses every call of the feature. |
| `features.containers` | Mac | run | `false`, `true` | Off refuses every call of the feature. |
| `features.contextFiles` | Both | agent | `false`, `true` | Off refuses every call of the feature. |
| `features.customImages` | Mac | run | `false`, `true` | Off starts no image session. |
| `features.desktopSSH` | Mac | agent | `false`, `true` | Off starts no Desktop run. |
| `features.memory` | Both | agent | `false`, `true` | Off refuses every call of the feature. |
| `image.base` | Mac | run | No order | This version takes only ubuntu-24.04. |
| `image.build.network.allow` | Mac | run | No order | A rule opens a host in mode allowlist, but limits its host in mode open. |
| `image.build.network.mode` | Mac | run | No order | This version takes only allowlist for a build. |
| `image.users` | Mac | run | No order | This version takes only an empty list. |
| `images.maxAgeDays` | Mac | run | The lower | An image is outdated sooner; images.autoRebuild then builds it again. |
| `images.sessionIdleMinutes` | Mac | run | The lower | An idle image session ends sooner. |
| `integrations.otlpEndpoint` | Mac | run | No order | It names one server; no server is stricter than another. |
| `integrations.trace` | Mac | run | `off`, `facts`, `content` | Less of a run leaves the Mac. |
| `log.heartbeatSeconds` | Both | run | The lower | Less time passes between two signed marks of the log. |
| `log.sealPolicy` | Both | run | `hybrid`, `pq` | hybrid needs two signatures on a seal, pq one of the two. |
| `mcp.servers.*.hosts` | Both | agent | No order | Each host becomes a rule of the run; see run.network.allow. |
| `mcp.servers.*.way` | Both | agent | `off`, `copy`; `off`, `connect` | copy puts its secrets in the machine, connect opens a port of the Mac. |
| `run.agent.args` | Both | agent | No order | Free text for the agent; what an argument opens only the agent knows. |
| `run.agent.effort` | Both | agent | No order | It changes the cost of a turn, not what the agent may do. |
| `run.agent.fold` | Both | agent | No order | It changes what the model reads, not what the agent may do. |
| `run.agent.hookSet` | Both | agent | No order | The sets are names in the definition of the agent. |
| `run.agent.importSettings` | Mac | agent | No order | This version takes only false, so nothing tells two values apart. |
| `run.agent.mcp.allow` | Both | agent | Fewer entries | Only listed servers are loaded. No list at all loads every server. |
| `run.agent.model` | Both | agent | No order | The models are names; none is stricter. |
| `run.agent.modelGateway.address` | Both | agent | No order | No address is stricter than another. |
| `run.agent.modelGateway.ceiling` | Both | agent | The lower | The run may cost less. Without a value the gateway's own ceilings hold. |
| `run.agent.signIn` | Both | agent | No order | The ways are names in the definition of the agent. |
| `run.agent.skipPermissions` | Both | agent | `false`, `true` | Off: the agent starts by asking before it acts. |
| `run.agent.subagents` | Both | agent | No order | It adds files the agent reads, and no right. |
| `run.changes.apply` | Both | run | No order | This version takes only manual, so nothing tells two values apart. |
| `run.changes.limits.maxBytes` | Both | run | No order | Nothing in this version reads it. |
| `run.changes.limits.maxDeletionPercent` | Both | run | No order | Nothing in this version reads it. |
| `run.changes.limits.maxDeletions` | Both | run | No order | Nothing in this version reads it. |
| `run.changes.limits.maxFiles` | Both | run | No order | Nothing in this version reads it. |
| `run.changes.protected` | Both | run | More entries | A listed file is changed only with an approval of its own. |
| `run.changes.protectedDefaults` | Both | run | `true`, `false` | On: the built-in list of protected files holds too. |
| `run.changes.review` | Both | run | No order | This version takes only run-end, so nothing tells two values apart. |
| `run.context.sift` | Both | agent | No order | It shortens what the agent reads; the log keeps the whole. |
| `run.env` | Both | run | No order | Free text; two values of one variable cannot be compared. |
| `run.filesystem.direct.snapshot` | Mac | run | `true`, `false` | On: there is a copy to go back to. |
| `run.filesystem.mode` | Both | run | `isolated`, `direct` | isolated works on a copy, direct on the folder itself. |
| `run.filesystem.volumes` | Mac | run | Fewer entries | Each entry is one more folder of the Mac in the machine. |
| `run.guest.user` | Both | run | No order | This version takes only agent, so nothing tells two values apart. |
| `run.keepRunning` | Mac | run | `false`, `true` | Off: a restart ends the run. |
| `run.maxMinutes` | Both | run | The lower | The run ends sooner. Without a value a session has no limit. |
| `run.maxModelCalls` | Both | run | The lower | The run ends sooner. Without a value a run has no limit. |
| `run.network.allow` | Both | run | No order | A rule opens a host in mode allowlist, but limits its host in mode open. |
| `run.network.allowPrivate` | Both | run | Fewer entries | Private addresses are closed but for the listed ones. |
| `run.network.blockAddresses` | Both | run | More entries | A listed address is never reached. |
| `run.network.blockCountries` | Both | run | More entries | An address of a listed country is never reached. |
| `run.network.deny` | Both | run | More entries | A listed host is never reached, in every mode. |
| `run.network.disable` | Both | run | No order | It takes rules away; see run.network.allow. |
| `run.network.mode` | Both | run | `blocked`, `allowlist`, `open`; `blocked`, `agent-mcp` | Each reaches more than the last; only agent-mcp opens ports of the Mac. |
| `run.network.quic` | Both | run | No order | This version takes only false, so nothing tells two values apart. |
| `run.network.recordBodies` | Both | run | No order | On keeps more proof, off less private text; each is strict for somebody. |
| `run.network.registry.cooldownDays` | Both | run | No order | This version takes only 0, so nothing tells two values apart. |
| `run.network.registry.installScripts` | Both | run | No order | This version takes only true, so nothing tells two values apart. |
| `run.network.tlsPassthrough` | Both | run | Fewer entries | The traffic of a listed host is not read or checked. |
| `run.ports` | Mac | run | Fewer entries | Each entry opens one port of the machine to the Mac. |
| `run.profile` | Both | run | `strict`, `open-network`, `direct`, `full-access` | In each key it sets, a profile is at least as open as the last. |
| `run.restart` | Mac | run | `never`, `after-restart`, `always` | The run comes back in fewer cases. |
| `run.security.exclude` | Both | run | More entries | A listed file never enters the machine. |
| `run.vm.cpus` | Both | run | The lower | The run gets less of the computer. |
| `run.vm.memory` | Both | run | The lower | The run gets less of the computer. |
| `run.vm.profile` | Both | run | No order | The sizes are names a person may define. |
| `security.canaries` | Mac | run | No order | This version takes only false, so nothing tells two values apart. |
| `security.pauseOnCanary` | Mac | run | No order | This version takes only false, so nothing tells two values apart. |
| `security.terminalFilter` | Both | run | `true`, `false` | On: control codes of the program do not reach the terminal. |
| `storage.bodyRetentionDays` | Mac | run | No order | Nothing in this version reads it. |
| `storage.keepRunsDays` | Mac | run | No order | Nothing in this version reads it. |
| `vm.freeSpacePauseGB` | Mac | run | The higher | Runs are paused while more space is free. |
| `vm.freeSpaceStartGB` | Mac | run | The higher | A run needs more free space to start. |
| `vm.standbyIdleSeconds` | Mac | run | No order | A sleeping VM saves power; it changes nothing a run may do. |

<!-- End of the made table. -->

## 8. Vectors

[`tests/fixtures/policy-vectors/`](../tests/fixtures/policy-vectors/README.md) holds cases for every
section, with answers written by hand from this file. `make vectors` checks the Swift code and the table
above against them. `orders.json` holds a pair of values for each key with an order, and the stricter
one, so an order that is turned round is found.

## 9. Where the code and other texts differ

| Text | The code |
|---|---|
| ADR 0011: `force` and `defaults` pass "the same schema and meaning checks" as the Global file | `force` does. In `defaults`, and for a value without effect in either, a finding is a warning |
| ADR 0011: `allow` has "a range with `min` and `max`" | Either may be missing |
| `KeptRunLimits.swift` compares two settings of a kept run on its own | It takes the chains of the network mode from section 7. For a run that comes back it goes further in two places, and may: it holds `run.network.recordBodies` at `true`, so the new run keeps no less proof than the old one, and it holds the earlier value of some keys this version does not act on. Here these have no order |
