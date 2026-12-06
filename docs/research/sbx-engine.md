# Docker Sandboxes (`sbx`) as a second engine for Aviary

Research note, 6 December 2026. Read-only: no sandbox was created, `sbx login` was not run,
and the sbx daemon was not started.

## Summary

**Recommendation: option C.** Add the missing features to Aviary's own VMs: a container
runtime in the base image, a live-folder mode over the virtiofs share that already exists, and
allowlist presets. Keep option A (Aviary drives `sbx`) as a later, optional engine, after a
spike. Drop option B (sbx with Aviary's gateway as its upstream proxy).

Why:

- sbx is a closed product ("All rights reserved"), needs a Docker sign-in, sends telemetry by
  default, and its upstream-proxy and custom-secret features are marked experimental.
- sbx already does policy, TLS termination and credential injection in its own host proxy.
  Aviary's gateway cannot replace that proxy, only sit behind it, and then it sees less.
- sbx's log is a per-host summary. Aviary's trace (requests, decoder, timeline) needs
  per-request data that sbx does not give.
- What sbx has and Aviary lacks (Docker inside the sandbox, a live folder, presets, detached
  sandboxes) is a moderate amount of work in Aviary's own code.

Marks used below:

- **VERIFIED**: read in the sbx docs, the installed binary, a local command, or Aviary's code.
- **GUESS**: inferred, not confirmed. Each guess is a spike item.

Docs are under `https://docs.docker.com/ai/sandboxes/` and
`https://docs.docker.com/ai/governance/local/`. Paths below are short forms of these.

## 1. Architecture on macOS, and control by another program

| Fact | Source | Mark |
| --- | --- | --- |
| Each sandbox is a microVM run by Docker's own VMM on Apple Hypervisor.framework, not on Virtualization.framework. | docker.com blog "Why microVMs"; strings `hv_vm_create`, `Hypervisor.framework` in `Sbx.app/Contents/Helpers/docker-docklet` | VERIFIED |
| The app is `/opt/homebrew/Caskroom/sbx/0.55.0/Sbx.app`, bundle `com.docker.sandboxes`, a menu-less helper. Needs arm64 and macOS 14 or later. | `brew info --cask sbx`, the bundle's Info.plist | VERIFIED |
| Inside each microVM runs a Linux guest with containerd; files are shared with virtiofs. | strings in `docker-docklet`; `/security/isolation/` | VERIFIED |
| A host daemon `sandboxd` serves a Unix socket. It starts on demand; no LaunchAgent is installed. | `sbx daemon status --json` printed `{"status":"stopped","socket":".../com.docker.sandboxes/sandboxes/sandboxd/sandboxd.sock"}`; `ls ~/Library/LaunchAgents` | VERIFIED |
| State lives in `~/Library/Application Support/com.docker.sandboxes/` and `~/Library/Caches/com.docker.sandboxes/`. | `ls` of both folders | VERIFIED |
| The socket speaks a private gRPC API (`sbx.v1.Sandbox`, `sbx.v1.Operation`). It is not documented. | strings in the `sbx` binary | GUESS |
| Another program can drive sbx through the CLI. It is built for scripts: `--format json|yaml`, results on stdout, errors on stderr, `--force` for confirmations, `sbx events --json` as an NDJSON stream. | `/workflows/automation/` ("Run sandboxes in CI") | VERIFIED |
| `sbx exec` returns the command's exit code; 125 when sbx could not run it; 127 for a missing command. A confirmation without a terminal fails with exit 1. | `/workflows/automation/` | VERIFIED |
| Main commands: `create`, `run -d`, `exec`, `ls`, `stop`, `rm`, `cp`, `ports`, `policy`, `secret`, `settings`, `events`, `daemon`, `template`. | `sbx --help`, `sbx <cmd> --help` | VERIFIED |
| A sandbox persists until `sbx rm`. After `create`, it stops when no session holds it. `run -d` keeps it running until `stop`. | `/usage/` | VERIFIED |
| Default memory is half the host's; the root disk is 20 GB. | `sbx run --help`; `/faq/` | VERIFIED |

Answer: yes, a program can drive sbx, through the CLI and its JSON output. The socket API is
private, so Aviary would depend on CLI output that Docker says is stable only in JSON form.

## 2. Network

| Fact | Source | Mark |
| --- | --- | --- |
| All outbound TCP leaves through a host-side proxy. HTTP and HTTPS go through a forward proxy, which can inject credentials. Other TCP goes through a transparent proxy. | `/security/isolation/` | VERIFIED |
| Three presets: `allow-all`, `balanced` (deny by default plus a baseline allowlist), `deny-all`. Set with `sbx policy init`. `balanced` is the default. | `/ai/governance/local/network-rules/` | VERIFIED |
| Rules are global or per sandbox (`--sandbox`): `sbx policy allow|deny network HOST [--method --path --query --protocol]`. A deny wins over an allow. An HTTP rule can only narrow a host allow. | `sbx policy allow network --help`; governance reference | VERIFIED |
| Rule changes "take effect immediately" on running sandboxes. | network-rules page | VERIFIED |
| A request that no rule matches, under `balanced` or `deny-all`, becomes an approval request: `sbx policy approval ls|inspect|respond`. | `sbx policy approval --help` | VERIFIED |
| `sbx policy check network HOST` tests a rule (exit 1 when denied). | `sbx policy --help` | VERIFIED |
| `sbx policy reset` restarts the daemon and stops all sandboxes. | governance page | VERIFIED |
| DNS uses a resolver inside the sandbox network that applies the policy. | `/security/isolation/` | VERIFIED |
| UDP is off. It is experimental: needs `platform.allowExperimentalFeatures`, `feature.udp-egress` and rules with `--protocol udp`. | `/configuration/settings/`, network-rules page | VERIFIED |
| ICMP is always blocked. No traffic between sandboxes; no access to the host's Docker daemon. | `/security/isolation/` | VERIFIED |
| Matching is by TLS SNI or the Host header. On connections it does not decrypt, the inner Host is not checked, and a shared IP can leak access. | governance reference, limits | VERIFIED |
| Log: `sbx policy log [SANDBOX] --json --limit 0` returns `{updated_at, allowed[], blocked[]}`. Each entry: `sandbox_id, host, proxy_type, rule, reason, count, first_seen, last_seen`. | `/ai/governance/local/test-monitor/`; `/workflows/automation/` | VERIFIED |
| The log is a per-host summary. It has no method, path, size or body, and no follow mode. | same | VERIFIED |
| `sbx events` carries per-request network data. | none found | GUESS (probably not) |
| A paid organization policy overrides local allow rules. | `/ai/governance/` | VERIFIED |

Compared with Aviary: Aviary's gateway (`gateway/internal/netstack`, `dnsgate`, `policy`,
`proxy`, `sniff`, `inject`) gives a per-request record and feeds the trace page. sbx gives
counts per host.

## 3. Upstream proxy: can Aviary's gateway be the upstream?

| Fact | Source | Mark |
| --- | --- | --- |
| Upstream proxy support is experimental and "subject to change". | `/configuration/upstream-proxy/` | VERIFIED |
| Set with `sbx settings set proxy.sandbox <url>`; `http(s)://`, `socks5(h)://`, PAC, `system`, `direct`. Basic auth only in the URL on macOS. | same | VERIFIED |
| The setting is per user, not per sandbox. Existing sandboxes keep the old upstream until `sbx daemon restart`. | same, "When changes take effect" | VERIFIED |
| Policy is applied first; the upstream sees only traffic sbx already allowed. | same, "Authentication" | VERIFIED |
| Only HTTP and HTTPS go to the upstream. Other TCP does not. | `/security/isolation/` | VERIFIED |
| On the forward path sbx ends TLS with its own CA, which the sandbox trusts. `forward-bypass` and transparent traffic pass without TLS termination. | `/security/isolation/` | VERIFIED |
| sbx then opens a new TLS connection to the origin through the upstream with `CONNECT host:443`. The upstream sees only an encrypted tunnel, unless sbx's host side trusts the upstream's CA. | troubleshooting, "certificate error" | GUESS |
| sbx's host side trusts the macOS system trust store, so Aviary's CA would have to be added there (an administrator step). | `tls.allowNegativeSerial` setting; troubleshooting page | GUESS |

Answer: technically possible for HTTP and HTTPS only. What Aviary loses:

- Its own allow and deny decisions come second; sbx decides first.
- Credentials: sbx has already swapped headers before the upstream. Aviary placeholders
  would work only if Aviary can decrypt, which needs its CA in the system trust store.
- Non-HTTP TCP, DNS and UDP never reach Aviary.
- One setting for all sandboxes of the user, a daemon restart for each change, and a feature
  Docker may change.
- The trace loses the guest side: Aviary cannot tell which sandbox a request came from,
  unless each sandbox gets its own upstream port, and that is not per-sandbox either.

## 4. Credentials

| Fact | Source | Mark |
| --- | --- | --- |
| Secrets are stored in the macOS Keychain with `sbx secret set <service>`, global or `--sandbox`. A value can also come from `--ref` (1Password `op://`, AWS ARN) or `--command`, refreshed every 55 minutes by default. | `/configuration/credentials/`, `sbx secret set --help` | VERIFIED |
| The proxy writes the auth header on HTTPS to the service's declared domains. The sandbox sees a sentinel such as `proxy-managed`. | same | VERIFIED |
| Built-in services include `anthropic` (api.anthropic.com, console.anthropic.com, claude.ai, mcp-proxy.anthropic.com), `openai`, `github`, `google`. | same, built-in services table | VERIFIED |
| Custom secrets (experimental): `sbx secret set-custom --host --env --header --value-stdin`. The sandbox sees a placeholder `sbx-cs-<random>`; responses are masked. | same | VERIFIED |
| OAuth sign-in is kept on the host for Claude Code, Codex, Cursor and Droid. | `/agents/claude-code/` | VERIFIED |
| Changes apply to running sandboxes without a restart. SSH agent forwarding is on by default. `sbx reset` deletes all secrets. | credentials page, settings page | VERIFIED |
| There is no in-memory, per-run secret: each value goes to the Keychain first. `--command` could ask Aviary for it instead. | credentials page | GUESS |

Compared with Aviary: the model is the same (placeholder in the guest, real value added on the
host). Aviary keeps the value under its own control; sbx keeps it in a Keychain item that
the user's own `sbx` runs can also use.

## 5. Workspace modes

| sbx mode | How it works | Source | Mark |
| --- | --- | --- | --- |
| Direct (default) | The folder is mounted read-write over virtiofs at the same path. Changes reach the Mac at once. No review. Hard links are a known issue. | `/usage/`, `/workflows/git/` | VERIFIED |
| Clone (`--clone`) | The repo is mounted read-only at `/run/sandbox/source`; the agent works in a private clone. The Mac gets a git remote `sandbox-<name>`, fetched over the daemon socket; it fails while the sandbox is stopped. | same | VERIFIED |
| Mountless | No mount; work in `/home/agent/workspace`. | `/usage/` | VERIFIED |
| Extra mounts | `PATH[:TARGET][:ro]`, always direct. | `sbx run --help` | VERIFIED |

Aviary today:

- Isolated workspace: the project is copied into a workspace folder
  (`daemon/aviaryd/Workspace/SessionCopy.swift`, `WorkspaceBuilder.swift`). The VM sees that
  copy through one virtiofs share, tag `share`
  (`daemon/aviaryd/VM/LinuxConfig.swift`, `directorySharingDevices`). Changes go through
  review, apply and undo (`daemon/aviaryd/Changes`). VERIFIED.
- Direct mount is in the specification but deferred by ADR 0006
  (`docs/adr/0006-first-version-scope.md`). Amendment part E lists what must be solved when it
  returns: tools on the Mac that later run files from the folder, hard links out of the
  project, and empty mount-point folders. VERIFIED.
- `ShareRoot.swift` already checks a project root by device and inode against forbidden
  folders and re-checks before sharing (`Kind.project`, FS-11 tests). VERIFIED.

A live-folder mode in Aviary therefore needs: the share pointed at the project root instead of
the copy, the part E findings handled, a run-end warning for changed `.git/hooks` and
`package.json` (FS-15), and the secret-file listing before start (FS-14). sbx's clone mode is
weaker than Aviary's review: it gives a git remote, not a reviewed change set with undo.

## 6. Containers inside one sandbox

| Fact | Source | Mark |
| --- | --- | --- |
| Each sandbox has a private Docker Engine with Compose. Its containers are not visible on the Mac. | `/workflows/development/`, sbx-releases README | VERIFIED |
| `sbx ports publish SANDBOX [[IP:]HOST:]PORT[/proto]` binds on loopback. Services must listen on 0.0.0.0. | `sbx ports --help`, `/usage/` | VERIFIED |
| Builds inside the sandbox need the sbx proxy CA. | troubleshooting page | VERIFIED |
| Aviary's base image is the Ubuntu 24.04 arm64 cloud image plus a cloud-init template. Neither installs Docker, containerd or Podman. The only "docker" hits in `guest/` are a credential file name and an admin group in the cleanup code. | `imagebuilder/internal/fetch/source.go`, `imagebuilder/templates/base-user-data.tmpl`, `grep -ri 'docker\|containerd' guest imagebuilder` | VERIFIED |

Adding Docker to Aviary's VM: install `docker.io` (or containerd plus nerdctl) in the base
build, put the agent user in a non-admin path to it (the cleanup code treats the `docker`
group as an admin group, which is correct: it is root-equivalent inside the VM), and trust the
gateway's per-run CA in containers. Container traffic leaves through the same VM network, so
the gateway sees it with no extra work. GUESS until built.

## 7. Always-on across a restart of the Mac

| Fact | Source | Mark |
| --- | --- | --- |
| The sbx daemon has no LaunchAgent and starts on the first command. | `ls ~/Library/LaunchAgents`; `sbx daemon status` | VERIFIED |
| Docs do not say whether detached sandboxes come back after a reboot. | all pages read | VERIFIED (absence) |
| One open issue reports trouble after long uptime (docker/sbx-releases#163). | GitHub | VERIFIED |
| Detached sandboxes stay stopped after a reboot until a command starts them. | none | GUESS |
| Aviary's daemon is a launchd job managed by the app (`apps/Aviary/Core/Sources/DaemonSupervisor.swift`). Aviary VMs live for one run; there are no long-lived VMs. | code | VERIFIED |

Neither side is always-on today. In Aviary it needs a "keep running" run kind and a restart
of those VMs when the daemon starts.

## 8. Licence, account, limits, telemetry

| Fact | Source | Mark |
| --- | --- | --- |
| Closed source: "Copyright 2026 Docker Inc. All rights reserved." | `https://github.com/docker/sbx-releases/blob/main/LICENSE` | VERIFIED |
| The CLI and local compute are free, also for commercial work. Cloud sandboxes are pay-as-you-go. Organization governance is paid. | `/faq/` | VERIFIED |
| A Docker account sign-in is required. Scripts can sign in with a personal access token. | `/faq/`, `/workflows/automation/` | VERIFIED |
| Telemetry goes to Docker by default: commands and, when signed in, the username; not prompts or code. Off with `sbx settings set telemetry.disabled true` or `SBX_NO_TELEMETRY=1`. Diagnostics upload is a separate setting. | `/faq/`, `/configuration/settings/` | VERIFIED |
| Feature flags are fetched from Docker (`unleash-toggles-production.json` in the cache folder). | `ls ~/Library/Caches/com.docker.sandboxes/sandboxes/` | VERIFIED |
| Terms of service for redistribution or driving sbx from another product were not read. | none | GUESS (open) |

For Aviary this means: every user of an sbx engine needs a Docker account, Aviary cannot ship
sbx inside its own package, and Aviary's privacy promise must name Docker's telemetry.

## 9. Options

### Option A: Aviary drives sbx and translates its rules into sbx policy

What works:

- Docker inside the sandbox, ports, detached sandboxes, templates: all from sbx.
- Host, method and path rules map onto `sbx policy allow|deny network`, per sandbox.
- Built-in and custom secrets map onto `sbx secret set` and `set-custom`, per sandbox.
- Live changes to rules without a restart.

What the promise loses:

- The trace: only per-host counts, so no Anthropic decoder rows, no per-request timeline.
- Aviary's own DNS gate, firewall and TLS interception: sbx's proxy replaces them.
- Review with undo: only sbx clone mode (a git remote), or Aviary copies the project into a
  folder and mounts that, then reviews it as today.
- Secrets pass through Docker's Keychain items; global rules are shared with the user's own
  sbx use.
- A Docker account and Docker telemetry for every user.
- An experimental, closed dependency whose flags change between releases (v0.48.0 already
  broke JSON output).

Packages that change:

- New: `daemon/aviaryd/Engine` (engine protocol, sbx driver, JSON parsing).
- `daemon/aviaryd/Runs` (pick the engine per run), `daemon/aviaryd/Gateway` (feed
  `RecordSink` from `sbx policy log`), `daemon/aviaryd/Config` (engine setting),
  `apps/Aviary/Features/Settings` and `Runs` (engine shown and chosen).
- `docs/v1-amendments.md` and an ADR for the second engine.

Size: about 12 to 16 small tasks, plus the spike.

### Option B: sbx with Aviary's gateway as its upstream proxy

What works: HTTP and HTTPS that sbx already allowed reach Aviary's gateway.

What the promise loses: everything in option A, plus:

- Aviary's rules come after sbx's, so Aviary cannot open what sbx blocks.
- Without Aviary's CA in the macOS system trust store, Aviary sees only `CONNECT` tunnels.
  With it, a per-run CA is no longer per run, and adding it needs an administrator.
- One upstream for all sandboxes, a daemon restart for each change, an experimental feature.

Packages that change: those of option A, plus `gateway/cmd/av-proxy` (an upstream listener
with `CONNECT`) and `gateway/internal/ca` (a long-lived CA).

Size: about 16 to 20 small tasks, with a high risk that the spike fails on TLS trust.

### Option C: no sbx; add the same features to Aviary's own VMs

What works: the whole promise stays (own VM, own gateway, per-run CA, per-request trace,
review and undo, no third-party account).

Features to add, each one an amendment:

| Feature | Packages | Small tasks |
| --- | --- | --- |
| Container runtime in the base image, CA trust for containers | `imagebuilder/templates`, `guest/linux/internal/provision` | 3 |
| Published ports from the VM to Mac loopback | `daemon/aviaryd/VM`, `daemon/aviaryd/Runs`, `guest/linux/internal/run` | 3 |
| Live folder (Direct mount) with the part E findings, FS-3 to FS-15 | `daemon/aviaryd/Workspace`, `daemon/aviaryd/VM`, `daemon/aviaryd/Runs` | 5 |
| Network presets (balanced allowlist, deny-all) and approve-on-block | `gateway/internal/policy`, `daemon/aviaryd/Config`, `apps/Aviary/Features/Settings` | 3 |
| Long-lived runs that restart with the daemon | `daemon/aviaryd/Runs`, `apps/Aviary/Core` | 3 |

Size: about 17 small tasks, no external account, no spike on a third-party product.

## 10. Spike commands for option A (the owner runs them after `sbx login`)

Run in a scratch folder. They create one sandbox named `aviary-spike` and remove it at the
end. Telemetry is turned off first.

```text
sbx settings set telemetry.disabled true
mkdir -p /tmp/aviary-spike && cd /tmp/aviary-spike && git init -q
sbx policy init deny-all
sbx create --name aviary-spike shell /tmp/aviary-spike
sbx run -d aviary-spike
sbx exec aviary-spike -- curl -sI https://example.com          # expect a block
sbx policy approval ls --json                                   # expect one approval request
sbx policy allow network example.com --sandbox aviary-spike
sbx exec aviary-spike -- curl -sI https://example.com          # expect 200, no restart
sbx policy allow network api.github.com --sandbox aviary-spike --method GET --path /zen
sbx exec aviary-spike -- curl -s -X POST https://api.github.com/zen   # expect a block
sbx policy log aviary-spike --json --limit 0                    # check the fields
sbx events --json &                                             # watch while the next line runs; stop it after
sbx exec aviary-spike -- curl -sI https://example.com
sbx exec aviary-spike -- docker run --rm hello-world            # Docker inside the sandbox
sbx exec aviary-spike -- sh -c 'dig example.org; nc -u -w1 1.1.1.1 53 </dev/null; echo $?'
sbx ls --json                                                   # note the state
```

Then restart the Mac, and before any other sbx command:

```text
sbx daemon status --json        # expect stopped
sbx ls --json                   # does aviary-spike come back running?
```

Upstream test (option B), only if option B is still wanted:

```text
sbx settings set proxy.sandbox http://127.0.0.1:18080   # a logging proxy on the Mac
sbx daemon restart
sbx exec aviary-spike -- curl -sI https://example.com   # does the proxy see CONNECT only?
sbx settings set proxy.sandbox system
sbx daemon restart
```

Clean-up:

```text
sbx rm --force aviary-spike
sbx policy init balanced
rm -rf /tmp/aviary-spike
```

Record for each line: exit code, stdout, and whether it matched the expectation.

## 11. Open questions for the owner

1. Is a Docker account and Docker telemetry acceptable for any Aviary user? If not, options A
   and B are out and only option C remains.
2. Do you want option C's features (Docker inside the VM, live folder, presets, long-lived
   runs) in that order, or is one of them more urgent?
3. Live folder means bringing Direct mount back from ADR 0006. Do you accept losing review
   and undo for runs in that mode, with the warnings of FS-14 and FS-15?
4. Should Docker inside the VM be on for every run, or only for agents or projects that ask
   for it?
5. Should the option A spike run at all now? It needs your `sbx login` and about 20 minutes.
6. If option A is ever built, is a per-host network log enough for runs on that engine, with
   the trace page showing "not reported" for the rest?
