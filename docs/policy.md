# Aviary policy

A policy is one file that an administrator places on a Mac to fix, limit or preset Aviary's
settings. Without a policy, the person who uses the Mac decides every setting. With a policy,
the person decides only what the policy leaves open.

This page is for administrators. Two ready examples are in `docs/examples/`:
[a strict company](examples/policy-strict-company.yaml) and
[a small team](examples/policy-small-team.yaml). The design is in
[ADR 0011](adr/0011-policy-document.md).

## 1. Where the policy lives and who owns it

Aviary reads one of two files. It only reads them. It never writes a policy and never asks for
`sudo`.

| Place | Who writes it | Shown to the person as |
|---|---|---|
| `/Library/Application Support/Aviary/policy.yaml` | An administrator | POLICY |
| `~/.aviary-preview/policy.yaml` in the installed app | The person | POLICY (own) |

The system file counts only when all of these are true:

- the file and its folder are owned by root;
- neither is writable by group or others;
- neither is a link.

If the system file exists but fails this check, Aviary ignores it, shows a notice, and uses the
person's file if there is one. If both files are valid, the system file wins and the person's file
is ignored with a notice. The person's own file is a self-imposed policy: the person can change
or delete it.

To place a system policy (run these in the folder that holds your `policy.yaml`):

```sh
sudo mkdir -p "/Library/Application Support/Aviary"
sudo install -o root -g wheel -m 644 policy.yaml "/Library/Application Support/Aviary/policy.yaml"
sudo chown root:wheel "/Library/Application Support/Aviary"
sudo chmod 755 "/Library/Application Support/Aviary"
```

Check the file before and after you place it:

```sh
aviary config validate policy.yaml
aviary config policy
```

A policy that exists and is not valid stops every new run. Aviary shows the problems and does
not fall back to "no policy". Fix the file or remove it. Until then:

- Aviary itself starts and works, so runs, logs and the reason stay in view.
- If Aviary read a valid policy since it started, that one stays in force for everything else, such
  as a change to a living run. If not, every feature a policy can switch off is off and no setting
  can be saved.
- If Aviary starts with such a file, runs that keep running wait. They come back at the next start of
  Aviary with a valid policy or none.

A forced value that this version of Aviary cannot do, such as `run.guest.user: root`, makes the
policy not valid. The same value in `defaults` gives a warning: a run that uses it does not start and
names the policy, and a run whose settings say something else starts. A limit in `allow` with no value
its key takes gives a warning too. It still refuses every other value, so nobody can set the key. A
value that has no effect is also a warning.

The same folder may hold `managed.yaml`, in which an administrator names the server and may ask
for a sign-in. See [the server](server.md).

## 2. The document

A policy is a YAML file. JSON also works, because JSON is YAML.

```yaml
schema: 1
kind: Policy
id: acme-engineering
version: 12
force: { ... }
defaults: { ... }
allow: { ... }
```

| Field | Meaning |
|---|---|
| `schema` | Always `1`. |
| `kind` | Always `Policy`. |
| `id` | The policy's name, shown to the person. Lower case letters, digits and `-`, 1 to 63 characters. |
| `version` | A whole number of 1 or more. Raise it with each change. |
| `force` | Values no level may change. Same shape as the Global file. |
| `defaults` | Values that replace Aviary's built-in defaults. The person may change them, within `allow`. Same shape as the Global file. |
| `allow` | Per key path: what a lower level may choose. |

Nothing else is allowed at the top level. A key may be in `force` or in `allow`, not in both.
A value in `defaults` must be allowed by `allow`.

Only keys of class `policy` may appear. A key of class `preference` is the
person's own choice, and a policy that names one is not valid. Keys that identify things
(`project.id`, `id`, `name` and similar) cannot be named either.

`allow` has three forms, one per key:

| Form | Use for | Example |
|---|---|---|
| A list of values | A key with a fixed set of choices | `run.profile: [strict, open-network]` |
| A range with `min`, `max` or both | A number | `run.vm.cpus: { max: 8 }` |
| Patterns | A list key of rule `ceiling` | `run.network.allow: { hosts: ["*.acme.example"] }` |

Patterns may also be written as a plain list. The object form uses one member: `hosts`,
`paths` or `names`. A pattern is exact text, `*` for anything, `*.example.com` for the
subdomains of `example.com` (not `example.com` itself), or a path prefix that ends in `/`.

## 3. How the policy folds into a run's settings

Aviary builds each run's settings from levels. A higher level wins over a lower one.

1. Built-in defaults
2. Policy `defaults`
3. Global file
4. Project file
5. Run (flags and the run's own settings)
6. Policy `force`

Rules:

- `force` wins over everything, a run flag included. A forced value is locked.
- A value that a lower level wrote and `allow` does not permit is refused. Aviary lists it as
  refused, names the policy, and uses the next lower level's value. If nothing allowed is left,
  it uses the policy's default, or else the first allowed value.
- So a limit does not only narrow. With `allow: {run.network.mode: [open, blocked]}` a person who chose `allowlist` gets the built-in
  `open`. Aviary warns at such a limit. Say what shall stand in with `defaults: {run: {network: {mode: blocked}}}`.
- A model or effort outside `allow` follows the same rule. A policy that allows a model or effort
  that no shipped agent offers is valid, with a warning.

### Lists

Each list key has one rule.

| Rule | What it means | Keys |
|---|---|---|
| `add` | Under `force`, the policy's entries are always present. No level can remove or disable them. | `run.network.deny`, `run.network.blockAddresses`, `run.network.blockCountries`, `run.changes.protected`, `run.security.exclude` |
| `ceiling` | Under `allow`, every entry of a lower level must match a pattern. Under `force`, it acts as `add`. | `run.network.allow`, `run.network.tlsPassthrough`, `run.network.allowPrivate`, `run.agent.mcp.allow`, `mcp.servers.*.hosts`, `run.filesystem.volumes`, `run.ports`, `image.build.network.allow` |
| `replace` | Under `force`, the policy's list is the list. | `run.agent.args`, `access.kinds`, `access.answers` |

`access.kinds` and `access.answers` use `replace` because their entries grant something rather
than restrict it.

When a policy forces or limits the agent's model, effort, permission mode, hook set or sign-in
way, the person's own agent arguments (`run.agent.args`) and agent variables in `run.env` (names
that start with `ANTHROPIC_`, `CLAUDE_`, `CODEX_` or `OPENAI_`) are refused, so they cannot steer
the agent around the policy. To let some arguments through, list them under
`allow: run.agent.args`. Arguments given as a run flag are checked against the same list.

When no level sets the sign-in way, the run takes the first allowed way that has a stored
credential.

## 4. What a living run may change

A person can change some settings while a run is going: the network mode, a network rule, the
agent's permissions, a project setting, an MCP server's way. Every such change, and every write
of a configuration file, passes one check against the policy the run started under.

- A refused change changes nothing. The answer names the policy's id and version.
- Aviary refuses to write a file at either policy path.
- A run keeps the policy it started with until it ends. A new policy applies to new runs.

## 5. Feature switches and access limits

These keys are in the Global file and in `force`, `defaults` and `allow`. All default to on.

| Key | Switches off |
|---|---|
| `features.browser` | The agent browser |
| `features.containers` | Containers in the run's VM and their tab |
| `features.desktopSSH` | Claude Desktop sessions over SSH. A Desktop run does not start. |
| `features.memory` | Memory files, links and proposals |
| `features.contextFiles` | Reading the agent's files in a running VM |
| `features.customImages` | Custom image sessions. A session does not start. |

A call to a feature that is off is refused and names the policy.

`access.kinds` limits which kinds of request the agent may make: `host`, `port`, `folder`,
`root`, `ssh`, `path`, `key`. A kind not listed is denied at once, with an event that names the policy.
`access.answers` limits the answers the access dialog offers besides deny: `once`, `session`,
`project`. Deny is always offered. An answer that is not offered is refused if sent.

### What "containers off" means

When `features.containers` is off, the run's VM does not start the user's Podman socket. It makes
`podman`, `docker`, the container runtimes, `newuidmap` and `newgidmap` root-only, and it removes
the agent user's ranges from `/etc/subuid` and `/etc/subgid`. A VM image with an older guest
does not start the run and asks for a rebuild.

Limits of this control: root obtained later through an access request can undo it, and a user
namespace with a single id mapping (`unshare --user`) stays possible. Neither gives the agent a
container runtime by default. To close the first gap, remove `root` from `access.kinds`.

## 6. The number keys

These Global keys have a range. Each default equals the behaviour before the key existed. Use
`force`, `defaults` or `allow` with a range.

| Key | Default | Range | Meaning |
|---|---|---|---|
| `log.sealPolicy` | `hybrid` | `hybrid`, `pq` | The signature family that seals the log |
| `log.heartbeatSeconds` | 60 | 15 to 600 | Seconds between log seals during a run |
| `integrations.trace` | `off` | `off`, `facts`, `content` | What of a run goes to the trace server of `integrations.otlpEndpoint` |
| `vm.standbyIdleSeconds` | 60 | 30 to 3600 | Idle seconds before a VM goes to standby |
| `vm.freeSpacePauseGB` | 2 | 2 to 200 | Free disk (GB) below which a run pauses |
| `vm.freeSpaceStartGB` | 5 | 5 to 500 | Free disk (GB) needed to start a VM. Not below the pause value. |
| `access.answerTimeoutSeconds` | 120 | 30 to 120 | Seconds Aviary waits for an answer to an access request |
| `desktop.idleMinutes` | 30 | 5 to 480 | Idle minutes before a Desktop session ends |
| `images.sessionIdleMinutes` | 120 | 15 to 480 | Idle minutes before an image session ends |
| `app.unlockMinutes` | 5 | 0 to 60 | Minutes that one password keeps the lock of the window open. 0 asks each time |

Two more number keys belong to a run, so the global file and a project file may set them too:

| Key | Default | Range | Meaning |
|---|---|---|---|
| `run.maxMinutes` | none | 1 to 1440 | Minutes a run may last. Unset: no limit for a session, 120 for a task (`--task`). At the limit the run ends as interrupted. It does not apply to the run of Claude Desktop, also when a policy sets it: that run ends after `desktop.idleMinutes` without a connection |
| `run.maxModelCalls` | none | 1 to 1000000 | How many calls a run may make to a model. Unset: no limit. It holds for the run of Claude Desktop too |

**A model gateway.** A server of your own can stand between the runs and the provider. It holds the keys of the provider and
counts the cost. Two keys send the model calls of a run there:

| Key | Default | Where | Meaning |
|---|---|---|---|
| `run.agent.modelGateway.address` | none | global file, one run, policy | `https://<host>[/<path>]`, on port 443. A project file cannot set it: the file could send your key to another host |
| `run.agent.modelGateway.ceiling` | none | also a project file | What one run may cost, in the unit of the gateway. Of two values the smaller one holds |

With an address the run has one way to sign in, a key of that gateway, and it cannot reach the provider. The key never enters
the machine of the run, and a key that you stored for one address is not sent to another. Each call says which run makes it and the
ceiling of the run. When the gateway says that the ceiling of the run is reached, the run ends as interrupted with the reason
`model-gateway-ceiling`. Another ceiling, such as the one of a person for a day, ends only a run with nobody there. Aviary speaks the
form of iRaven Odin: the fields `odin-tag-run` and `odin-run-ceiling`, and the answer 429 with the code `ceiling_reached`.

On a cluster the program that starts the run names the host of the address beside the sign-in, and seals the key to it. So the key
goes to no other host, whatever the cluster says. `aviary-run` does this by itself.

**The limit on model calls.** The network gateway counts the requests of the run to a model. It refuses the one after the
limit, and the run then ends as interrupted, with the reason `model-call-limit` and the limit in the record of its end.

- Every request that would leave for the provider counts, also one that is tried again or answered with an error. All
  programs and subagents of the run share the count. A request for a count of tokens does not count, and neither does one
  that Aviary refuses for another reason.
- The gateway knows a call by its address: the paths of Anthropic (`/v1/messages`, its batches, `/v1/complete`), of OpenAI
  (`/v1/responses`, `/v1/chat/completions`, `/v1/completions`, `/v1/batches`) and of the ChatGPT sign-in of Codex. A batch is
  one call. A model at another address, such as a company's own, is not counted unless its rule names a request schema.
- A WebSocket to one of these addresses is refused under a limit, since the calls in it cannot be counted. A run with a limit
  does not start when `run.network.tlsPassthrough` covers one of the hosts.
- A pause and standby change nothing. A kept run that comes back is a new run and counts from zero, as its minutes do.
- `allow: {run.maxModelCalls: {max: 500}}` gives every run a limit of 500, and a project can only ask for less.

The free-space values can only be raised. The floors (2 GB and 5 GB) are built in, so no
policy can lower a safety limit.

## 7. What the person sees

- **App, Settings, All settings.** A read-only list of every key of class policy or preference,
  grouped, with its value, its source (DEFAULT, POLICY DEFAULT, GLOBAL, PROJECT, POLICY) and a
  lock on forced keys. The lock names the policy. A run's Settings tab shows a lock on a forced
  row, names the policy, shows the allowed values or range, and cannot save the row.
- **`aviary config policy`.** The policy in force: source, path, id, version, SHA-384, and any
  notices or problems.
- **`aviary config keys`.** Every key with its class, default, allowed values, list rule and
  source. Add `--json` for machine output and `--built-in` for the built-in lists.
- **`aviary config show`.** The effective settings, with policy values marked.
- **`aviary config validate <file>`.** Checks a policy file before you place it. It reports a key in
  both `force` and `allow`, a default that is not allowed, a key that is not of class policy, a
  range on a non-number, patterns on a key that is not a ceiling list, and a forced value no
  run could start with. It shows a warning for such a preset and for a value without effect.

## 8. The policy in the log

At its start, each run records the policy's id, version, source and the SHA-384 of the file, or
that there was no policy. The installation log gets an entry when the policy that the daemon
reads changes.

### The server's policy

Somebody who is signed in to a server of Aviary also has its policy ([ADR 0015](adr/0015-policy-from-the-server.md)).
The app hands the document to the daemon. The daemon judges it and keeps it.

The app asks for it every 15 minutes while you are signed in ([when the app asks](server.md#when-the-app-asks)).
A run that is going keeps the rules it began with.

A document is taken when it is valid, at most 1 MiB, and its version is higher than the last one taken from
that server, or it has that version and the same bytes. A refused document changes nothing: the last good one
holds, and the refusal is kept. The count stays after a sign-out, and another `id` does not start it anew.

A server may answer that it holds no policy. With none taken from it before, you are signed in and it adds no
rule. One taken before stays in force; a company withdraws rules with a higher version that has fewer of them.

For a new run, and for `aviaryd image build`, `aviaryd base build` and the daemon's own limits at start:

- The server's policy and the one of the Mac (the system file, else your own) both hold. The stricter value
  wins. The server comes first.
- The record of the run names each document: source, id, version and SHA-384, and for the server the time it
  was fetched.
- With nobody signed in, nothing changes.

A run is refused, and nothing is chosen for you, in these cases:

| The message says | Why | What to do |
|---|---|---|
| "the server's policy cannot be read" | The kept document is missing or changed, the Keychain does not answer, or no valid document came at sign-in | Sign in again, or sign out |
| "the policies cannot hold together", with the key and both documents | The two policies have values that cannot be compared | Change one of the two |

`aviary config policy` shows each document that takes part with its source, id, version, SHA-384 and time of
fetching, and what holds together. It asks the daemon; when the daemon does not run it says so.

While it is refused, no setting is saved. The daemon still starts, so that you can sign in again or sign out; its
own limits change only at its next start.
A living run keeps the policy it began with. A resumed or restarted run is a new run and meets the policy of that moment.

## 9. What is not in this version

- A policy from a server older than Odin 0.6.0: such a server has no documents.
- A signature. The system policy is protected by its file owner only. The person's own policy is
  self-imposed.
- Groups or per-user policies.
- An MDM configuration profile.
- A forced agent version. The image installs only the version its builder pins, checked against a
  pinned SHA-256. A forced version needs one pinned digest per version, so `agents.<id>.version`
  has no key.
- Pinning the governed values inside Codex. For Claude Code, Aviary writes a barred
  Allow all (`run.agent.skipPermissions`) and a forced or limited model into the agent's managed
  settings, so a project's settings file cannot get around them; Codex has no managed settings
  file in its definition, so a project's Codex configuration can still change its model or
  approval mode during the run. When the policy bars Allow all, a run of such an agent says so in
  its notes. A task with nobody there (`aviary codex run --task`) does not start then: Codex
  0.174.0 runs its commands without asking when nobody can answer, whichever approval policy it is
  given, so the limit would hold nothing. When only the person's own settings ask for permission,
  the task starts and says so in a warning. Claude Code refuses such a tool call, so its tasks start
  under both. Which agent does what is `launch.headless.refusesWithoutAnswer` in its definition.
  To rule out what a project's own settings can change, turn the agent off with `agents.<id>.enabled: false`.
- An image too old to hold those settings. The start is refused; rebuild the image, or choose another
  one when the run pins a version or uses a golden image.

## 10. Every key a policy may name

The keys are those that `aviary config keys --json` calls `policy`; a test holds this table to them. "Shapes" says
which of `force`, `default` (under `defaults`) and `allow` the key takes. For `allow`, a number
key takes a range and the other keys take a list of values. `agents.*.enabled` and `mcp.servers.*`
keys apply to each agent id or server name.

| Key | Shapes or list rule | Default |
|---|---|---|
| `access.answerTimeoutSeconds` | force, default, allow | `120` |
| `access.answers` | list, rule replace | `[once, session, project]` |
| `access.kinds` | list, rule replace | `[host, port, folder, root, ssh, path, key]` |
| `agents.*.enabled` | force, default | `true` |
| `app.unlockMinutes` | force, default, allow | `5` |
| `desktop.idleMinutes` | force, default, allow | `30` |
| `failClosed` | force, default | `true` |
| `features.browser` | force, default | `true` |
| `features.containers` | force, default | `true` |
| `features.contextFiles` | force, default | `true` |
| `features.customImages` | force, default | `true` |
| `features.desktopSSH` | force, default | `true` |
| `features.memory` | force, default | `true` |
| `image.base` | allow | none |
| `image.build.network.allow` | list, rule ceiling | none |
| `image.build.network.mode` | force, allow | `allowlist` |
| `image.users` | force (sudo) | none |
| `images.maxAgeDays` | default, allow (max) | `14` |
| `images.sessionIdleMinutes` | force, default, allow | `120` |
| `integrations.otlpEndpoint` | force, default | none |
| `integrations.trace` | force, default, allow | `off` |
| `log.heartbeatSeconds` | force, default, allow | `60` |
| `log.sealPolicy` | force, default, allow | `hybrid` |
| `mcp.servers.*.hosts` | list, rule ceiling | none |
| `mcp.servers.*.way` | force, allow | `off` |
| `run.agent.args` | list, rule replace | none |
| `run.agent.effort` | default, allow | none |
| `run.agent.fold` | force, default, allow | none |
| `run.agent.hookSet` | force, default | none |
| `run.agent.importSettings` | force, default | `false` (no effect in this version: nothing reads it, and `true` is refused) |
| `run.agent.mcp.allow` | list, rule ceiling | none |
| `run.agent.model` | default, allow | none |
| `run.agent.signIn` | default, allow | none |
| `run.agent.modelGateway.address` | force, default, allow | none |
| `run.agent.modelGateway.ceiling` | force, default, allow (max) | none |
| `run.agent.skipPermissions` | force, default | `true` |
| `run.agent.subagents` | force, default, allow | none |
| `run.changes.apply` | force, default, allow | `manual` |
| `run.changes.limits.maxBytes` | force, default, allow (max) | `20 MB` |
| `run.changes.limits.maxDeletionPercent` | force, default, allow (max) | `20` |
| `run.changes.limits.maxDeletions` | force, default, allow (max) | `50` |
| `run.changes.limits.maxFiles` | force, default, allow (max) | `200` |
| `run.changes.protected` | list, rule add | none |
| `run.changes.protectedDefaults` | force | `true` |
| `run.changes.review` | force, default, allow | `run-end` |
| `run.context.sift` | force, default, allow | `off` |
| `run.env` | force, default | none |
| `run.filesystem.direct.snapshot` | force, default | `true` |
| `run.filesystem.mode` | force, default, allow | `isolated` |
| `run.filesystem.volumes` | list, rule ceiling | `[]` |
| `run.guest.user` | force, default, allow | `agent` |
| `run.keepRunning` | force, default, allow | `false` |
| `run.maxMinutes` | force, default, allow (max) | none |
| `run.maxModelCalls` | force, default, allow (max) | none |
| `run.network.allow` | list, rule ceiling | none |
| `run.network.allowPrivate` | list, rule ceiling | `[]` |
| `run.network.blockAddresses` | list, rule add | `[]` |
| `run.network.blockCountries` | list, rule add | `[KP]` |
| `run.network.deny` | list, rule add | `[]` |
| `run.network.disable` | never drops a policy rule | none |
| `run.network.mode` | force, default, allow | `open` |
| `run.network.quic` | force, default | `false` |
| `run.network.recordBodies` | force, default | `true` |
| `run.network.registry.cooldownDays` | force, default, allow (min) | `0` |
| `run.network.registry.installScripts` | force, default | `true` |
| `run.network.tlsPassthrough` | list, rule ceiling | `[]` |
| `run.ports` | list, rule ceiling | `[]` |
| `run.profile` | force, default, allow | `open-network` |
| `run.restart` | force, default, allow | `after-restart` |
| `run.security.exclude` | list, rule add | `[.env, .env.*, *.pem, *.key, *.p12, *.pfx, *.jks, *.keystore, id_rsa*, id_ecdsa*, id_ed25519*, .netrc, .git-credentials, .npmrc, .pypirc, .yarnrc.yml]` |
| `run.vm.cpus` | default, allow (max) | none |
| `run.vm.memory` | default, allow (max) | none |
| `run.vm.profile` | default, allow | `standard` |
| `security.canaries` | force, default | `false` |
| `security.pauseOnCanary` | force, default | `false` |
| `security.terminalFilter` | force, default | `true` |
| `storage.bodyRetentionDays` | force, default, allow (min, max) | `30` |
| `storage.keepRunsDays` | force, default, allow (min, max) | `0` |
| `vm.freeSpacePauseGB` | force, default, allow | `2` |
| `vm.freeSpaceStartGB` | force, default, allow | `5` |
| `vm.standbyIdleSeconds` | force, default, allow | `60` |
