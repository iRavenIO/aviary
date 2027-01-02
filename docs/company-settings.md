# What a company can set from the server

For an administrator. A company writes one document with its rules, and each Mac that is signed in takes it from the
server ([how](policy.md#the-servers-policy)). This page says for each area what such a document can force today, and what
it cannot. The form of the document, and every key, is in [policy.md](policy.md).

A rule is a company rule: a person cannot open what it closes. A personal setting such as the menu bar icon is no rule.

## The firewall

| What you want | Key | On a Mac | On a cluster |
|---|---|---|---|
| Only listed hosts, or no network | `run.network.mode` | Yes | Yes. A cluster has `allowlist` and `blocked`, and refuses a run that must be `open` |
| The hosts that a person may allow | `run.network.allow` under `allow` | Yes | Yes |
| A host that is always closed | `run.network.deny` | Yes | Yes |
| Addresses that are always closed | `run.network.blockAddresses` | Yes | Yes |
| Countries that are always closed | `run.network.blockCountries` | Yes | Yes |
| Services in the private network | `run.network.allowPrivate` | Yes | Not from here. The `guardExceptions` of the `ClusterPolicy` do this |
| QUIC, and connections that stay closed to Aviary | `run.network.quic`, `run.network.tlsPassthrough` | Yes | Both stay off. A document that wants them on refuses the run |
| The contents of requests in the record | `run.network.recordBodies` | Yes | Stays off. A document that wants it on refuses the run |
| New versions of packages wait some days; no install scripts | `run.network.registry.*` | Yes | No. A run under such a rule is refused |

Tests hold this: on a Mac `whatTheServerClosesNobodyOpensAgain`, on a cluster
`TestAHostThatTheServerCloses`, `TestTheFirewallOfTheCallersServer` and `TestACountryReachesTheGateway`.

**A rule that a place cannot carry out never falls away in silence.** The run is refused, and the message names the key.

## The other areas

| Area | Keys | On a Mac | On a cluster |
|---|---|---|---|
| Agent: which one, model, effort, arguments, sign-in, permission questions | `agents.*.enabled`, `run.agent.*` | Yes | Yes. An agent that a policy holds to its questions is held by a file of root. Codex has no such file: its own settings can turn the questions off |
| MCP servers and hooks | `mcp.servers.*`, `run.agent.mcp.allow`, `run.agent.hookSet` | Yes | `run.agent.mcp.allow` and `run.agent.hookSet` for Claude Code. A run of Codex with one of them is refused, and so is a run under `mcp.servers.*` |
| How long, and how many calls to a model | `run.maxMinutes`, `run.maxModelCalls` | Yes | Yes |
| Size of the machine | `run.vm.cpus`, `run.vm.memory` | Yes | Yes, when the request names the size. Otherwise the run is refused |
| Files that a run never gets | `run.security.exclude` | Yes | No. A run under such a rule is refused |
| How changes come into the project | `run.changes.*` | Yes | Always by hand, by the person who takes the result. A rule that wants another way refuses the run |
| Questions of a run to a person | `access.*` | Yes | Yes, in a run with a terminal. A person answers with `aviary-run answer`. In a run with nobody there what is not allowed is closed |
| Root in the machine | `run.guest.user` | Yes | It can be closed. Only the `ClusterPolicy` grants it |
| Images | `image.base`, `image.users`, `image.build.network.*`, `images.*` | Yes | Not from here. The `images` of the `ClusterPolicy` are the list |
| The record | `failClosed`, `log.*`, `storage.keepRunsDays`, `storage.bodyRetentionDays` | Yes | Always on, in the core. `log.sealPolicy: pq` refuses the run |
| The trace of runs, sent to a server | `integrations.trace`, `integrations.otlpEndpoint` | Yes | Not from there |
| Parts of Aviary, on or off | `features.*` | Yes | They are no part of a run there |
| The lock of the window, free space, standby | `app.unlockMinutes`, `vm.freeSpace*`, `vm.standbyIdleSeconds` | Yes | They mean nothing there |

## Where a cluster takes its rules from

Two documents hold for a run on a cluster, and the stricter value wins:

1. the `ClusterPolicy`, which the administrator of the cluster sets through the [chart](../chart/README.md);
2. the document that the caller sends with the run.

A cluster does not ask the server by itself. So a caller who leaves the document of the company out is held by the
`ClusterPolicy` alone: write there what must hold for everybody
([#74](https://github.com/iRavenIO/aviary/issues/74)).

## What no document can set, and why

| What | Why not |
|---|---|
| `server.address`, `server.clientId` | A document must not say where the next document comes from. The [administrator's file](server.md#the-administrators-file) does |
| `app.launchAtLogin`, `app.menuBarIcon`, `app.banner`, `app.terminalApp`, `run.changes.openReviewWindow`, `advanced.*` | They change what a person sees and not what a run may do |
| `storage.root`, `storage.undoRetentionDays`, `storage.workspaceRetentionDays`, `images.keepVersions`, `images.concurrentBuilds`, `images.autoRebuild`, `images.containerCacheLimitGiB`, `vm.warm.*`, `vm.memoryBudgetPercent` | They depend on the disk and the memory of one Mac |
| `image.*` apart from the keys above, `run.image.version`, `vm.profiles` | They say what one project needs. What counts is which base and which network a build may use, and for that there are keys |
| `run.filesystem.syncFromMac`, `run.filesystem.vmLocal` | They choose how a project's own files get into its machine, and open nothing. `run.filesystem.mode` is the rule |
| A key or a password | A document is not secret: every Mac shows it. A rule can name the place of a key by its name. On a Mac that has no key there, a run is refused and the message names the place |
| A change for a run that is going | A run keeps the rules it began with, so that its record names one set of rules for the whole run. Stop the run when it must not wait for its end |
