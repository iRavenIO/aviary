# Aviary v1: amendments to the specification

Date: 13 November 2026. Owner: Kousha Ghodsizad.

The build specification (`agentbox-build-specification-r2.pdf`) stays the source of truth for behaviour. This document lists where v1 differs from it. Read the specification section first, then the amendment that names it. Where the two disagree, this document wins for v1.

The amendments come from a design review of 13 November 2026: five reviewers read the specification and the research proposal in full, and the findings behind amendments A1, A2, A3, A4, A6, B1, B2, B4, B5, B7 and C1 were checked again against the specification's text. Nothing in the review was tested in a real VM; the spikes (ADR 0005) and the milestones do that. Amendments B14 to B18 were added on 14 November 2026 from the finding of spike 1 (`docs/spikes/s1-network-door.md`), and B19 from building M0. B20 and the port numbers of A1 come from M1 planning on 20 November 2026 (`docs/plans/m1-plan.md`).

Names follow ADR 0001 (`aviaryd`, `av-proxy`, `~/.aviary/`). Section and test numbers are the specification's.

Status of each part:

- Part A, B and C: accepted corrections.
- Part D: accepted by the owner on 13 November 2026 and recorded in [ADR 0007](adr/0007-minimal-failure-behaviour.md). These fill in behaviour the specification marks TODO, which needs the owner's yes (spec 18).
- Part E: deferred by ADR 0006, listed so nothing is mistaken for a gap.

## Part A: guarantees stated more strongly than the mechanism supports

By decision D4 an overstated guarantee is a defect. Each item changes the mechanism where that is cheap, and the wording where it is not.

### A1. The guest must not be able to pose as Aviary's guest agent (spec 8.2, 14.3)

The specification has the guest connect to the host on vsock ports 1024 to 1027. On Linux any unprivileged process can open such a connection, so the agent could send control messages, terminal data or files as if it were `aviary-guest`.

Change: `aviary-guest` listens on vsock ports below 1024, which only root can bind in the guest, and `aviaryd` connects in. The host opens each channel once per boot. A test in the security suite has an unprivileged guest process try to open or serve each channel and fail.

Ports, from M1 planning: control 1020, terminal 1021, events 1022, bulk 1023. The guest serves one host connection per channel at a time and takes a new one only after the old one has closed. That is how "once per boot" is read, so the resend after a reconnect in spec 14.3 still works. The heartbeat is a control message (spec 14.3), not an event.

### A2. The daemon reads VM output without a sandbox (spec 6.1, 7.5, 7.7, 14.3)

Spec 7.5 says every host component that reads VM output is sandboxed and holds no long-lived secret. `aviaryd` is not sandboxed, reads the Keychain and can write every project, and it parses vsock frames, the console, model API bodies and file trees sent back from the guest.

Change:

- Spec 7.5 and 7.13 name `aviaryd` as the exception, and state the consequence: a bug in a host component that reads VM output, together with a sandbox escape where one applies, gives the attacker the user's account, including Aviary's configuration and records.
- Files received from the guest (saved agent state) are a flat list of relative path, mode and bytes. The host writes regular files only, below a fixed folder opened by descriptor, without following links, with no `..`, under a per-run limit on count and bytes.
- Model API decoding runs in the sandboxed `av-proxy`, which sends structured events to `aviaryd`. Decided in M5 (plan ruling E19): it stays in `av-proxy`. The daemon checks the fields of each event and stores captured bytes without parsing them.

### A3. Model API events are not all host-observed (spec 11.1, D12, 2.6)

The host sees every request and response, but the content of a request (system prompt, user messages, tool results) is written inside the VM. Only the response side (assistant text, tool calls, stop reason, usage) comes from outside.

Change: response-derived events keep trust class `host`. Request-derived events are shown as "sent by the agent, seen by the host", with their own glyph, and never read as a fact the host verified.

### A4. What the hash chain proves (spec 7.11)

Any process running as the user can rewrite the event store and recompute the chain.

Change of wording only: "The chain detects accidental damage, and any change made after a chain head that was exported or copied elsewhere. It does not protect the record against software running as the user." The chain stays; it is cheap.

### A5. Excluded secret files and git history (spec 9.1, 9.3, 9.11, 7.8)

Excluded files are removed from the workspace's working tree, but `.git` is copied whole, so `git show HEAD:.env` brings a tracked secret back.

Change: the wording becomes "excluded files are removed from the working tree; their content in git history stays readable by the agent". The workspace engine reads `.git/index` itself (no git on the host, MC-8 holds) and lists tracked paths that match an excluded pattern before the run and in Info. The cleaning of `.git/config` in 9.3 applies to every `config` file under `.git`. The same holds for MC-4: it covers credentials in Aviary's store, not secrets the user left in the project or put into an image.

### A6. Saved agent state crosses runs (spec 8, 8.7, 12.1)

`~/.claude/projects` and similar folders are saved at run end and restored into the next run, so text written in one run is model context in every later one. "Nothing a run does to its VM survives it" is true for the disk only.

Change: the wording says so. Info and the run banner show that saved agent state is restored, with its size and time, and the run can be started without it. Files received are written under the rules of A2.

### A7. Addresses that reach the Mac (spec 10.4, MC-7)

The block list misses forms that reach local services.

Change: the list is exact. Blocked always: `0.0.0.0/8`, `127.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/4`, `240.0.0.0/4`, `255.255.255.255`, `::`, `::1`, `fe80::/10`, `ff00::/8` and the Mac's own addresses, read again at each connect. IPv4-mapped and IPv4-compatible IPv6 addresses are unmapped before the check; NAT64 and 6to4 prefixes are decoded and checked as IPv4. Private ranges stay blocked unless a project lists them. Test NP-11 gains cases for `0.0.0.0` and `::ffff:127.0.0.1`. A name that resolves to the home router's public address (hairpin NAT) is an accepted limitation.

The macOS system proxy is not used in v1 (deferred, part E): behind a proxy the host never sees the real destination, so MC-7 could not be enforced. `aviary doctor` says so when a system proxy is set.

### A8. Forbidden share and apply roots are compared by identity (spec 9.8, 9.13, MC-3, MC-12)

A lexical path check passes when `~/.aviary` is a symbolic link into a project folder; the agent could then change its own policy through Apply.

Change: each forbidden folder (the home folder, `~/.aviary`, the data folder, system folders) is opened at check time. A project root is refused when the root, an ancestor, or a folder below it found by a scan that follows no links, is the same device and inode as a forbidden folder. Apply refuses to write into those identities, opens existing files without following links and without blocking, and refuses anything that is not a regular file.

### A9. Other wording (spec 2.6, 7.13)

- 2.6, containment: escaping needs a guest-kernel bug and a hypervisor bug, or one bug in a host component that reads VM output (see A2).
- 7.13: add "data encoded in requests to allowed destinations", mitigated by narrow rules. Test S-1 is narrowed to the channels it lists.
- 7.13: injected credentials are the user's own long-lived tokens. The credential sheet recommends fine-grained, read-only, expiring tokens; nothing mints short-lived ones.

## Part B: things that do not work as written

### B1. Pipe mode (spec 14.2, 14.3, 14.5, 3.3)

The guest always runs the agent on a pseudo-terminal with one merged output stream, so `claude -p` in a script does not read piped input, gets carriage returns in JSON output and cannot separate stdout from stderr.

Change: the start message carries whether stdin, stdout and stderr are terminals on the Mac. The guest uses a pseudo-terminal only for the ends that are, and pipes for the others, with a separate frame type for stderr. Signals received by the shim are forwarded; death by signal maps to exit code 128 plus the signal number. A short fixed list of non-secret variables is forwarded (`TERM`, `COLORTERM`, `LANG`, `LC_*`, `TZ`, `NO_COLOR`). A JSON round trip in pipe mode is part of the M2 gate.

### B2. The path pattern grammar and the GitHub rules (spec 10.4)

The grammar allows exact paths or a prefix ending in `*`, but the default GitHub rule is `/*/info/refs`.

Change: in a path pattern `*` matches exactly one segment and `**` matches the remainder. The GitHub fetch rule becomes `GET /*/*/info/refs` and `POST /*/*/git-upload-pack`. The downloads rule gains `GET /*/*/releases/download/**` on `github.com` and the release asset host GitHub redirects to (confirm the host name against a live redirect in M3). Tests run `git clone`, `git fetch` and a release download through the default rules.

### B3. Git remotes over SSH (spec 9.3, 10.4, 10.8)

Most projects have `git@github.com:` remotes, and the VM holds no SSH key.

Change: the guest's system git configuration rewrites `git@github.com:` and `ssh://git@github.com/` to `https://github.com/`, so fetches use the inspected HTTPS rule and the read token. The credential helper is registered for `https://github.com` only. For basic authentication the injector decodes the header and compares the password field with the placeholder.

### B4. A blocked host must produce a blocked request (spec 10.3, 10.11)

In allowlist mode an unlisted name gets NXDOMAIN, so no request is ever recorded and the Allow offer has nothing to show for a new host.

Change: in both modes every A query gets a synthetic address; nothing leaves the Mac either way. Refusal happens in `av-proxy`, with a 403 that explains itself for HTTP and a reset otherwise, and the block is recorded with name, method and path. HTTPS and SVCB queries get an empty answer in both modes.

### B5. One injector per run (spec 6.1, 6.4, 14.4)

A shared long-lived `av-injector` cannot receive a new run's sockets when sockets are passed only at spawn.

Change: `av-injector` runs once per run, starts and stops with that run's other helpers, and holds only that run's credentials.

### B6. Sandbox profiles (spec 6.1, 15.5, S-9)

"No files" stops a Go binary from starting, and the sandbox cannot filter by host name.

Change: every profile is deny-by-default plus a shared base (execute its own binary, read system libraries and the shared cache). `av-injector` adds only the lookups it needs for certificate trust and name resolution. Restrictions by host are enforced in the helper's code (the checks of 10.4), not by the profile. S-9 tests what the sandbox can enforce: files, inbound and outbound network. The exact rules are found by building them in M3.

### B7. Defaults that fit a 16 GB Mac (spec 8.11, 3.1, 8.3)

The default VM takes 12 GB and the budget is 75% of memory, so one VM fills a 16 GB Mac and a build blocks every run.

Change: the Standard profile's memory is the smaller of 12 GB and 40% of physical memory (6 GB on a 16 GB Mac). Builds use the Small profile. Setup builds a base image only for an agent that has a credential.

### B8. The shims must not fail silently (spec 3.1, 12.8)

For bash the block lands in a file a login shell never reads; for fish and after later shell edits the shim can be shadowed. `claude` then runs on the Mac while the user believes it runs in a VM.

Change: write `~/.bash_profile` for bash (creating it to source `~/.bashrc` if absent) and the end of `config.fish` for fish. Verify with the user's own shell as a login shell. `aviary doctor` and the app repeat the check at every launch and warn when a shim is shadowed. Setup ends by asking for a new terminal window.

### B9. Access to protected folders (spec 6.1, 9.3, 9.13, 3.12)

Projects under Documents, Desktop, Downloads or iCloud Drive are protected by macOS privacy controls, and no section says who asks for access.

Change: setup has a "Folder access" step that triggers the prompts from the app while the user is present. A denied folder refuses the run with a message that names the folder and where to grant access, before any VM boots. Which process the prompt is attributed to is verified in M2.

### B10. Terminal filter default (spec 7.7)

Sequences in neither the pass list nor the drop list are undefined, and full-screen programs depend on some of them.

Change: CSI sequences pass by default except the listed report sequences. OSC, DCS, APC, PM and SOS are dropped by default except the listed titles and http or https links. Claude Code's paste and focus handling are part of the M2 gate.

### B11. Request forwarding (spec 10.7, 10.4)

Forwarding the canonical path changes signed URLs, and a 1 MiB limit with full buffering breaks uploads and streams in open mode.

Change: policy matches on the canonical form; the forwarded request keeps the original target after strict validation. Bodies stream, except model API bodies, which are buffered up to their rule's limit. Requests that no rule matches have no size limit in open mode.

### B12. Conversations inside one run (spec 11.3)

Claude Code interleaves several request streams (subagents, small side calls, token counting, compaction), which breaks matching "against the previous request".

Change: a request extends the thread whose last request is a prefix of its own (with cache markers stripped); otherwise it starts a new thread. Threads with a different system prompt are shown collapsed as side calls. A lost prefix with the same session is recorded as one "conversation compacted" event.

### B13. Smaller corrections

- Workspace build (9.3, MC-11): build the workspace in a folder that is never shared, delete excluded files, then rename it into the share folder.
- Checkpoint (9.5): freeze the run's processes in the guest before the flush, so no file is caught half-written.
- Clones (9.3, 9.4): build the baseline and the workspace with a walk that skips the VM-local folder names, so the host's `node_modules` is not cloned. The banner says "dependency folders start empty each run".
- Image clones (8.4): after a clone, clear the immutable flag and set mode 0600; retention clears flags before deleting. The guest grows the partition and file system when the disk grew.
- MC-2 wording (8.2, 8.3): the base build's read-only seed disk, which carries `aviary-guest`, is the one host-written device a build VM has.
- Precedence (D11, 13.3): in v1 the levels are defaults, Global, Project, Run.
- Keychain (7.8, 12.7): the login keychain with access limited to `aviaryd`; the items are created by `aviaryd`. The "this device only" attributes of 12.7 do not apply to that keychain and are dropped.
- Guest protocol (14): the guest's hello carries a protocol number; the host accepts the current and the previous one, and an older guest waits for an image rebuild.
- Subscription login (3.1, 12.3): setup shows the exact command to run on the Mac, outside Aviary, to obtain the long-lived token. The credential test runs for API keys only.
- `anthropic-account` (12.1, 7.9): the rule is defined from the host and path inventory recorded in spike 3.

### B14. Disk caching of the root disk (spec 8.2)

Spec 8.2 attaches the root disk with caching automatic and synchronization none. v1 uses caching **cached** and synchronization **fsync**, and keeps the balloon.

Reason: spike 1 lost 2 of 8 loaded runs to a guest whose loaded libraries and kernel went bad without any disk error. Corruption of Linux guests under Virtualization.framework with automatic caching is reported by UTM (issue 4840), Lima (issue 1957, fixed in its pull request 2026), Tart (issue 675), vfkit (issue 76) and Apple's own `container` tool (issues 614 and 867) up to macOS 26.2; each settled on cached. The spike did not prove this is what it saw. Verify in: every later spike and M1 run with these settings and a guest check that compares checksums of loaded system files; a repeat of the fault under them reopens the question.

### B15. The guest console (spec 8.2)

- The base image build sets `console=hvc0` on the kernel command line. The stock Ubuntu image logs to `tty1` and `ttyS0`, so without this a kernel panic leaves no trace.
- No login prompt runs on `hvc0` (`serial-getty@hvc0.service` is masked). A getty there hangs up every other writer on the console, and their output stops without an error.

### B16. Noticing that a gateway helper died (spec 6.4, ADR 0007)

The framework's callback for a disconnected network attachment did not fire when the network process was killed. `aviaryd` learns of a helper's death by watching the helper process, and treats that as the gateway crash of ADR 0007. The process that creates the socket pair closes its own copy of the helper's end after the helper starts; otherwise the pair outlives the helper and the guest keeps its link.

### B17. What `av-netstack` takes from gvisor-tap-vsock (spec 10.2, 15.2)

Used whole, the library relays UDP to the internet, forwards DNS to the Mac's resolver, answers with real addresses and connects to any address, the Mac's own included; none of that is a setting. `av-netstack` reuses its switch, frame handling and DHCP only, and supplies its own DNS (B4) and its own TCP handling (A7). Nothing leaves for a destination except through the proxy.

### B18. A slow Mac looks like a hung guest (spec 8, ADR 0007)

With the Mac saturated, a guest printed nothing for minutes while its state stayed "running". Timeouts for boot and for the guest agent's heartbeat must not end a run on their own; the first version reports "no response from the VM" and lets the person wait or stop. Exact timeouts stay open until M1 measures them.

### B19. Where the `aviary` command lives in the app (spec 15.4)

Spec 15.4 puts the command beside the app's executable in `Contents/MacOS`. On the Mac's default case-insensitive volume `aviary` and `Aviary` are one file name, so the command overwrites the app. The command is `Contents/Helpers/aviary`; the shims and the path set up for the shell point there. `aviaryd` stays in `Contents/MacOS`.

### B20. Claude Code enters the base image by its native installer (spec 8.3, 12.1, 12.3)

Spec 12.1 gives Claude Code's install script as `npm install -g @anthropic-ai/claude-code@${version}`, and 12.3 installs the npm package at a pinned version. Spec 8.3 step 4 lets the build VM reach the npm registry and the agent's download hosts; step 5 installs Node.js 22 LTS and then the agent at its pinned version.

Change, decided by the owner on 20 November 2026: the base image build installs Claude Code with its native installer, not with npm. The version is pinned on the day the base build is approved. The build checks the downloaded binary against a SHA-256 written into the base image template in the same commit. The installer's address, its checksum source and its download host are read from Claude Code's official documentation before that build, not written from memory; the download host is the one the build rules of 8.3 step 4 allow for the agent. The agent no longer needs the npm registry. Node.js 22 stays in the base image, because 8.3 step 5 lists it apart from the agent. The verify command stays `claude --version`.

Verify in: the M1 base image build, which checks the binary's SHA-256 and the version it reports.

## Part C: the build plan for v1

### C1. Faults in spec 16

- Gate B needs the scripted sessions of 17.9, which need the decoders of M5 and the agents of M8, yet gate B blocks M4 and M5.
- M3 closes on Claude Code behaviour that 12.3 verifies only in M8.
- M2 and M3 close on suites with cases that need screens, record events or monitor rules from later milestones.
- The terminal filter, the sandbox profiles and the denial of server-side tools are scheduled in M7 but needed from the first run.
- Release is blocked by the macOS guest gate.

### C2. The v1 order

Spikes first (ADR 0005), then:

| Step | Content | Spec sections, trimmed by ADR 0006 |
|---|---|---|
| M0 | Foundations: repository layout under the Aviary names, configuration (Global, Project, schemas, precedence with origins, frozen effective configuration), database, design tokens, app shell | 4, 13, 15 |
| M1 | Linux VM and images: image builder, the Claude Code base image, project images, VM manager, the Linux guest agent with the vsock direction of A1 | 8.1 to 8.8 |
| M2 | Run path: XPC, the shims and CLI, the terminal relay with the filter and pipe mode, Isolated workspace, share boundary, folder access, Claude Code bring-up | 3.1 to 3.4, 9.1 to 9.4, 9.13, 12.3, 12.8, 14 |
| M3 | Gateway: `av-netstack`, `av-proxy`, `av-injector`, each with its sandbox profile; both modes for HTTP and HTTPS; the run CA; credential slots; model API request checks; build network policy | 10, 7.7, 7.8, 7.9 |
| M4 | Changes: checkpoints, `av-diff`, Review, the apply engine with journal, conflicts and undo | 3.5 to 3.8, 9.5 to 9.8, 9.10, 9.11 |
| M5 | Record: the Anthropic decoder, flow and file events, trust labels of A3, the event store and chain, Timeline | 11.1 to 11.3, 11.5, 11.7 |
| M6 | Screens of ADR 0006 | 4, 5 |
| M7 | Verification: the security suite for v1, fuzzing, traceability | 17.10, 7 |
| M11 | Release: signing, notarization, the disk image, setup, uninstall | 15.5, 15.6, 16.12 |

The numbers are the specification's, so a step can be looked up there. M8, M9 and M10 are not part of v1.

Rules for every step:

- Each mandatory control is closed by the step that builds its feature, with its test, not in M7.
- A step's plan names the test IDs of spec 17 that can pass at that point; later steps re-run all earlier ones. A case that needs a later piece is marked with the step where it first runs.
- Before a step is planned, the sections it implements are read in full.
- Measurable closing conditions replace vague ones: a scripted terminal recording compared after a resize; a scroll test over 100,000 rows with a frame-time limit; install-to-first-run measured with downloads cached, on a fresh macOS user account.

### C3. Whether to merge the network helpers

The review suggests one gateway process per run (network stack and proxy together) plus the injector, which would remove a multiplexed protocol between two helpers. The guarantee that matters is that the injector never sees VM bytes, and that holds either way. Open question for the owner, to settle after spike 1 and before M3.

Spike 1 adds one fact: a listener inside the network stack, in the same process, served the guest at about 2 Gbit/s. It did not measure a hand-off to a second process, so it does not decide the question. Spike 3 builds the interception and is the place to compare.

Settled by the managing session on 2 December 2026 (M3 ruling G2): the two helpers stay separate, as the specification says. A fault in the frame parser must not reach the run CA key, which lives in the proxy.

### C4. A preview release before the full v1 (spec 16, ADR 0006)

The owner wants an app with every section visible before the full v1 is done, and confirmed
this scope on 27 November 2026. The preview is cut after M2 and the shell part of M6. It does
not change the v1 order of C2 and it removes nothing from v1.

| Part | Preview | Full v1 |
|---|---|---|
| Run Claude Code in a disposable VM, terminal, images | Real | Real |
| Dashboard, Runs, Images, Settings | Real | Real |
| Review and apply | Marked "Coming soon"; changes leave as an output folder | Real |
| Timeline and record | Marked "Coming soon" | Real |
| Full gateway: proxy, credential injection, network policy | Marked "Coming soon"; traffic goes through the base netstack | Real |
| Signing and notarization | No | Yes |

Rules for the preview:

- It does not keep the product's main security promise: the network is not controlled and
  keys are not kept out of the VM. Its first screen says so in plain words, and so does its
  README section.
- A section marked "Coming soon" shows no control that looks as if it works.
- No mandatory control is counted as closed because of the preview. Each one is still closed
  by the step that builds its feature (C2).
- Handing the preview to anyone but the owner is a release and needs the owner's word.

Reason: a working app early shows faults in the run path and the screens while the costly
parts (gateway, apply engine, record) are still to be built.

### C5. Five colour values that failed the contrast rule (spec 4.2, 4.8)

Spec 4.8 asks for a contrast of at least 4.5:1 for text. Five colour values of spec 4.2 did
not reach it on every surface they are used on. Each was darkened along its own hue until
the lowest ratio passed, and no further.

| Token | Theme | Spec value | New value | Lowest ratio now |
|---|---|---|---|---|
| textTertiary | light | #8A8E99 | #686A73 | 4.55 on bgRaised |
| relaxed | light | #9A7400 | #866500 | 4.58 on bgRaised |
| degraded | light | #C8372B | #C2352A | 4.63 on bgRaised |
| errorWord | light | #F96C5A | #B64F42 | 4.59 on bgCard |
| badgeAlertBackground | dark and light | #F14E4F | #CF4344 | 4.63 under white text |

The dark values of the first four are unchanged. The ALERT lane colour stays #F14E4F: it is
a mark, not text, and the 3:1 rule for marks was already met. `ContrastTests` now has no
list of known failures.

Reason: the preview is the first build a person reads on screen, and text below the
contrast rule is a fault of the spec's table, not a choice.

### C6. `previewRun` is not built in v1 (spec 14.1)

The specification lists `previewRun(StartRunRequest) -> RunPreview` among the daemon's methods. Its only consumer is the New Run sheet, which ADR 0006 defers past v1.

Change, decided by the managing session on 2 December 2026 (M2b ruling T2): v1 does not build `previewRun`. The effective configuration with origins stays available through `effectiveConfig`. The method comes back with the New Run sheet.

Reason: a method without a caller cannot be tested against a use, and splitting the start of a run into "decide" and "do" for it would change the path every run takes.

### C7. Build progress is pulled, not pushed (spec 14.1)

The specification lists `subscribeBuild(buildId, sink)`, a sink in the client that the daemon calls with progress and log lines.

Change, decided by the managing session on 2 December 2026 (M2b ruling T14): v1 builds `readBuildLog(buildId, offset)` in its place. One call returns at most 64 KiB of the log, the next offset and whether the build has ended. `listBuilds` and `imageStatus` give the state. `aviary image build` and `aviary image logs -f` ask once a second.

Reason: a pull cannot flood a client, and the daemon keeps no list of sinks and no rule for a slow one. A build log grows by a few lines a second, so a pull once a second loses nothing a person can see. The sink can come back if a screen needs it.

### C8. A network alert blocks and records; it does not pause (spec 7.10, NP-13, NP-15, NP-16, S-11)

The specification pauses the VM, cuts its network and notifies when a placeholder goes to the wrong place or a foreign credential reaches a model API.

Change, decided by the managing session on 2 December 2026 (M3 ruling G5): v1 blocks the request, records an alert and adds a note to the run. The run goes on. The four tests expect "blocked and recorded".

Reason: ADR 0006 defers the monitor's pause rules and canaries, so v1 has no pause to give the person a choice. The placeholder is worth nothing outside the injector, so a blocked request leaks nothing. Ending the run for it would punish a false alarm. The pause comes back with the monitor.

### C9. Credential commands in the CLI (spec 12.7, 14.2)

The specification gives credentials a sheet in Settings and no command.

Change, decided by the managing session on 2 December 2026 (M3 ruling G14): v1 adds `aviary credential set <slot>`, `list` and `remove`. `set` reads the secret from a terminal prompt with no echo or from standard input, never from an argument, a file path or the environment. `list` never prints a secret.

Reason: the gateway is built before the Settings screen, and the owner needs a way to enter a key for the hand tests. The command stays afterwards for scripts. The Test button waits for the screen.

### C10. `av-proxy` creates the run CA (spec 10.6, 14.4)

The specification says `aviaryd` creates the certificate authority of a run and sends its key to
`av-proxy`. In v1 `av-proxy` creates the key and the certificate itself when it starts, and sends
only the certificate to `aviaryd`, as the first record on its record channel. `aviaryd` gives
that certificate to the guest.

Reason: the key then never leaves the one sandboxed process that uses it. It does not cross a
descriptor, and it never sits in the memory of `aviaryd`, which is not sandboxed. The code that
makes the CA is the reviewed Go package of M3 wave A; `aviaryd` would have needed a second
X.509 writer in Swift. The promise of 10.6 that the key is never on disk and never logged is
unchanged. A build gets its certificate the same way.

### C11. One call for an interrupted apply (spec 9.8, 14.1)

The specification says that after a crash in the middle of an Apply the person is offered
Finish or Undo, and it names no daemon call for that choice. v1 adds one method to the Changes
group: `resumeApply(applyId, choice)`, where the choice is `finish` or `undo`. `changeSet(id)`
reports an interrupted apply so a client knows to ask.

Reason: `apply` takes selections and starts a new apply, and `undo` is defined for a finished
one. Using either for a half-done apply would give one call two meanings. The M4 plan, ruling
H25, has the detail.

### C12. Open mode opens the agent's own rules too (spec 10.4, 7.9). Temporary

Decided by the owner on 2 December 2026, after the first use of the preview with a
subscription token. The request schema of `POST /v1/messages` refused the agent's request
(`context_management`, a field the current Claude Code sends), and other calls of Claude Code
to `api.anthropic.com` had no rule. The owner wants to use the preview now and to see what the
agent does, and to restrict it again later.

Change: with `run.network.mode: open` the agent's own rules are opened as well. Each rule that
names a schema or a credential becomes one rule for its host with every method and every path
and no request schema (`AgentRules.opened`, `daemon/aviaryd/Runs/RunParts.swift`). The rule
keeps its credential: the gateway still puts the secret in, the VM still holds only the
placeholder, and every exchange is still recorded. `allowlist`, the default, is unchanged: the
schema check and the path limits stay.

This sets aside, for open mode only, the sentence of spec 10.4 that rules decide schemas in
both modes (review finding A-1 of M3). It is to be taken back when the model API schema
follows the agent's real requests and the rule `anthropic-account` exists (amendment B13).
Until then open mode gives no protection against an agent that sends data to the model host
or anywhere else; it only keeps the secret out of the VM and records the traffic.

### C13. Events are pulled, and show within one second (spec 11.7, 16)

The specification pushes event deltas to subscribed windows over XPC and sets a budget of
300 ms from an event to its row in the Timeline.

Change: the app pulls. One call, `events`, gives the events of a run after an id; the app
asks every 500 ms while a Timeline or Network tab is shown and the run is active, and once for
an ended run. The budget for v1 is 1 s. Reason, as amendment C7: a pull cannot flood a client,
and the daemon keeps no list of sinks and no rule for a slow one. The record sink writes every
250 ms, so a pull cannot keep 300 ms.

### C14. The app's icon is the iRaven raven (spec 4.7)

The specification draws the icon as a white rounded square with a 2 x 2 grid of coloured
tiles, and the menu bar item as that grid.

Change (owner, 3 December 2026): one icon stands for every iRaven product, the raven of
iraven.io, beak to the right. The app icon is the raven on a dark tile in the macOS icon
shape (`scripts/make-app-icon.sh`). The menu bar item is the raven as a template image. The
mark in the sidebar is the raven. The raven's pictures are used as they are
(`apps/Aviary/Resources/Brand`); nothing redraws or recolours them.

### C15. A row opens a window made for its kind (spec 5.5, 5.8)

The specification expands a Timeline row in place and gives the Network tab an inspector.

Change (owner, 3 December 2026): a click on a row opens a window with tabs that fit the
kind of the row. A request has Overview, Request and Response, with the headers as a table
and a JSON body in order; a tool call has Input, Result and Details; a prompt, an answer and
a note have Text and Details; every other kind has Details. Reason: the owner found the
expansion in place too small to read a request or a tool call.

The captured headers and bodies come from `av-proxy` (plan ruling E25): at most 1 MiB of a
part and 256 MiB of a run, with the values of credential headers replaced by `[redacted]`.

### C16. A rule added during a run can be removed (spec 13.8)

The specification allows one change to a running run: Allow, which adds a rule.

Change (owner, 3 December 2026): the session panel shows a run's permissions and can remove
a rule that was added during the run. A rule of the start configuration and a rule with a
credential cannot be removed. A removal counts for new requests; an open connection goes
on. Every add and removal is written to the run's events. Switching the network mode of a
running run stays out (TODO-9).

## Part D: minimal decisions for open TODOs (ADR 0007)

A summary; the decision record is the authority.

| TODO | Proposed behaviour for v1 |
|---|---|
| TODO-5, disk full | A build does not start when free space is below the base image's target plus 5 GB; a run does not start below 5 GB. Running VMs are paused below 2 GB. Running out of space during Apply is handled like a crash: the journal restores the state before Apply. |
| TODO-1, TODO-2, TODO-6, VM or daemon crash, incomplete checkpoint | On restart the workspace as it stands becomes a change set marked incomplete. Manual Apply is allowed with a warning that the last writes may be missing. Reattaching a run stays TODO. |
| TODO-3, sleep and wake | Before the Mac sleeps every VM is paused and a host event records it; on wake the VMs resume and heartbeat timers reset. The warning before shutdown stays TODO. |
| TODO-8, gateway crash | The run ends as a Stop does: the final checkpoint is taken and the changes go to review. The run is marked Interrupted with the reason. Restarting helpers stays TODO. |

## Part E: deferred, not gaps

Deferred by ADR 0006, with the review findings that go with them and must be handled when each returns:

- **macOS guest.** The per-run certificate authority cannot be trusted without an interactive administrator step; a nested sandbox breaks Swift and Xcode tools, so the guest Seatbelt profile is dropped from the design until solved.
- **Direct mount.** Goal G2 and spec 2.6 must exclude it ("anything your own tools later run from the folder runs on your Mac as you, even during the run"); hard links reach files outside the project; empty mount-point folders appear in the real project.
- **Root and declared users.** The `guest-root` class; behaviour of Claude Code under root.
- **Guest sensor.** The audit rules can stall the agent's processes when the kernel queue fills; `sendto` must leave the rules.
- **Codex and Droid.** Codex may use a WebSocket transport by default, which the rule and decoder do not cover.
- **Registry guard.** The cooldown removes versions a project's own lockfile pins; it needs full package metadata.
- **Opaque protocols.** Stream identification waits forever on protocols where the server speaks first.
- **System proxy.** Cannot be combined with MC-7 as specified.
- **Warm VMs.** Spec TODO-15 goes with them.
- **Configuration extras, deferred screens, S-13 and S-14.**

Still open from the specification and untouched here: TODO-4, 9, 10, 13, 14, 16, 17, 18, 19 and OD-1 to OD-5.

## C17. The network mode of a live run can be switched (3 December 2026)

Decides TODO-9 of specification 13.8. The owner wants to see and change the permissions of a
session while it runs, the network mode among them. The daemon sends `set-mode` to the
helpers. A switch to `allowlist` closes the open connections that the rules do not allow. The
switch holds for that run only, is written as a host event, and never changes the project
file. Reason: the owner works in open mode for now (C12) and wants to narrow a run without
ending it.

## C18. Agent permissions are one visible setting (3 December 2026)

The agent's own permission prompts are a setting of the project. The session settings show
it and can change it. Two values work now: `ask` and `skip`. A third value, `acceptEdits`,
is named and refused until the agent's adapter file has arguments for it. A change holds
from the next start of the agent, because a running agent cannot be told from outside; it
can be made on an ended run too. Open mode does not fix the value. Reason: the owner wants
all permissions of a session in one place.

## C19. The agent's name is the first word of the command (3 December 2026)

`aviary <agent> run ...` starts a run, for example `aviary claude-code run`. The name is
read from the agent definition files, so a new agent needs no change to the parser.
`aviary run` stays and uses the default agent. A command name wins over an agent name.
Reason: the owner wants each agent to be a separate module that is added by implementing a
fixed set of interfaces. `docs/adding-an-agent.md` lists the parts that are not there yet.

## C20. A world map of a run's destinations (3 December 2026)

The Network tab shows where a run's connections went: one dot per place, larger with more
connections and bytes. The places come from the addresses the host really dialled. The
lookup uses tables inside the app and makes no network call. The app shows the source of
the tables (DB-IP, CC BY 4.0). With the city table the app is about 89 MB larger; the owner
accepted up to 300 MB. Places are approximate, and a service behind a CDN shows the CDN's
place. Reason: the owner wants to see at a glance where traffic goes.

## C21. Changes of a running run (3 December 2026)

The specification computes a run's changes when the run ends. The owner wants to see them
while the run goes on, and by time range. The daemon now also computes a live change set at
the end of each turn, read-only, from the VM's shared workspace. It leaves no trace in the
project folder or its repository, and it cannot be applied or discarded before the run
ends. Reason: a long run with many turns was a blank Changes tab until its end.

## C22. A Memory tab and lane (3 December 2026)

The run's page gets a "Memory" tab and lane: what the agent wrote to its own memory files,
as diffs, taken from its tool calls. Reason: the owner wants to follow what an agent
learns in a run. Writes made another way (a shell command) are not shown; the tab says so.

## C23. Run lifetime (3 December 2026)

A run ends when the agent exits or on Stop. Closing the last terminal no longer stops it. A
run can start with no terminal. Reason: the app and the CLI attach and detach freely (E77).

## C24. CLI run (3 December 2026)

`aviary run` starts in the background and returns. `-i` attaches; Ctrl-] leaves and the run
goes on. `--prompt` comes last and takes all words after it as the first prompt. Reason: the
person should not need a terminal per session (E78).

## C25. Terminal tab (3 December 2026)

The run's page gets a Terminal tab, first and default, with Play, Stop and Pause. The daemon
keeps the last 1 MiB of output per run for new viewers. Reason: the owner wants to watch and
type into a run from the app (E75, E76, E79).

## C26. Session page and menu bar (3 December 2026)

Runs opens the session page; the separate list and Back go. A left click on the menu bar icon
opens the newest session with the sidebar collapsed; a right click opens the menu. Opening the
app goes to the same page. The panel toggle sits in the window toolbar. Reason: fewer clicks
to reach a session.

## C27. Login and Dock (3 December 2026)

Settings gain "Open at login" (default off) and "Hide from the Dock when no window is open"
(default on). Reason: Aviary lives in the menu bar (E74).

## C28. Pin, rename and sort (3 December 2026)

Runs gain a title and a pin. Pinned runs sit on top; the list sorts by date, name or project
path. Reason: many sessions are hard to find by id (E69).

## C29. Diffs and file history (3 December 2026)

Diffs show a file header with a kind badge and old and new line numbers. The host watches the
shared workspace and keeps each version of each file, with limits, outside the project and its
`.git`. The trace shows read, create, write, edit and delete. This replaces the part of C22
that says writes made another way are not shown, for files in the workspace. Reason: the owner
wants to see each change of a file during a run (E65, E66, E70 to E72).

## C30. Delete and resume (3 December 2026)

An ended run can be deleted with all its data. A run can be resumed as a new run with the
agent's saved state and session; the agent definition gains `launch.resumeArgs` and
`launch.continueArgs`. Reason: old runs filled the list, and the owner wants to go on with a
conversation (E80, E81).

## C31. Standby and Pause (3 December 2026)

An idle run's VM pauses after 60 s with no terminal input or output, and wakes on the next
input, resize, attach or Stop; the input then arrives. It never pauses during the agent's
turn, so a model request is never cut. Pause in the Terminal tab does the same at once, and
is refused during a turn. Pause frees CPU, not memory. Protocol 11. Reason: idle background
runs (C23) held CPU with nobody watching (E82, E83, E95).

## C32. Real run size and clean-up after the end (3 December 2026)

A run shows the space it really holds (its private bytes, a lower bound), with a note that
Finder counts shared clones in full. When a run has ended and its Changes are all decided,
Aviary removes its working copy and trims its saved copies to the files it changed; diffs,
Undo, apply after Undo, history and resume keep working. A run whose Changes are not decided,
or that has no change set, is kept whole until the person decides or deletes it. Protocol 10,
schema 6; the standby step moves to protocol 11. Reason: the owner saw runs that looked like
4.4 GB each and a full disk (step 5b item F5, rulings E85 to E93).

## C33. Model and effort of the agent (4 December 2026)

Two new optional keys under `run.agent`, `model` and `effort`, at levels A and P. Each is 1 to
64 ASCII letters, digits, `.`, `-`, `_`, `[` or `]` and does not start with `-`. The agent's
definition says how the agent takes them: `launch.modelArgs` and `launch.effortArgs`, each with
its placeholder as one whole argument, the effort levels the agent accepts, and the models the
app suggests. An agent whose definition names none takes no setting. The daemon checks a value
when it is saved and again at every start and Resume; a value that fails is not passed, and
the run says so. A change holds from the next start or Resume; a running agent is not touched.
XPC `setAgentModel`, protocol 12. Reason: the owner asked on 4 December 2026 to change model
and effort from the app.

## C34. Files given to a Running run (4 December 2026)

A new XPC call `importFiles` takes open file handles and their names for a Running run and
copies the files into `vms/<vm-id>/share/inbox/`, which the guest sees as `/mnt/share/inbox/`.
It answers with the guest paths, `/mnt/share/inbox/<n>-<name>`, where `<n>` is a counter and
`<name>` is the last part of the given name reduced to ASCII letters, digits, `.`, `-` and `_`,
with no leading `.` or `-`, at most 100 characters, and `file` when nothing is left. Only
regular files are taken: no folder, link, device or pipe. At most 20 files a call, 100 MB a
file and 1 GB in the inbox; the copy may not bring the Mac's free space below the 2 GB at which
ADR 0007 pauses running VMs. Each file is created exclusively, without following a link, with
mode 0644, from the descriptor of the inbox folder, which is opened without following a link;
nothing outside `share/inbox` is written. The copy reads from the handle in a bounded loop, so
a file that grows while it is copied stops at the limit. A call that fails removes every file
it made. The inbox goes with the VM's folder at the end of the run, so before the run can be
deleted. Spike 2 showed that the guest's user can read every file of the share whatever its
owner and mode (`docs/spikes/s2-file-door.md`, check 1), so the guest and its image do not
change. Protocol 13. Reason: the owner asked on 4 December 2026 that a dropped or pasted file
reach the agent in the VM (ruling I2 of `docs/plans/m5-wave9-plan.md`).

Added after the independent review (4 December 2026): the daemon runs one import at a time,
so parallel calls cannot pass the inbox total or the free-space floor together. The size of
the inbox is summed without overflow and the count of its entries is bounded, because the
guest can write there (sparse files of any stated size). Each copy stops at the size seen at
its check. After the copy the daemon checks that the run is still Running on the same VM; if
not, it removes the call's files. A call with more than 20 handles or an over-long request is
refused before any work. The CLI hands over pasted paths only under the rules of ruling I4:
no hidden part, nothing under `~/Library`, no link, and not at all with `--no-paste-files` or
`AVIARY_NO_PASTE_FILES=1`.

## C35. Shell terminals in a Running run (4 December 2026)

A new XPC call `openShell` takes a run id, rows and columns, and answers with a socket that
carries `TerminalFrame`s, as `attachRun` does. Rows and columns must each be 1 to 1000; the
client, the service and the coordinator each refuse anything else. Only a Running run gets a
shell: a run that is Queued, Starting, Ending or ended is refused, and a run on standby is woken
first. The daemon opens one new guest connection on vsock port 1019 per shell and sends a resize
as its first frame. It relays one frame at a time both ways, so nothing grows: while the app
has not taken a frame, the daemon reads nothing more from the guest and the guest is held back,
so fast output such as `cat` of a large file keeps its shell. A shell whose app has taken
nothing for 30 seconds while output waits is closed. Toward the guest, a guest that does not read
holds the app back. Output the guest sent before it closed, such as its sentence when it refuses
a shell, and the exit frame reach the app before its socket closes. The
daemon parses every frame from the guest with the terminal decoder (at most 64 KiB a frame, only
the types the guest may send) and encodes it again for the app; an over-long, unknown or
wrong-direction frame, or any frame after the exit frame, closes that shell only. A later resize
from the app is clamped to 1 to 1000. At most 8 shells a run, counted before the guest is asked,
so opens at the same time cannot pass it. Closing the app's socket closes the guest connection at
once, also while a write to the guest waits, and the reverse; the end of the run closes every
shell and frees the count. Nothing of a shell's input or output is recorded: nothing of it goes
to `terminal.cast`, the events or the trace. While a shell is open the run does not go to standby
by itself; Pause by hand still works, and opening a shell or input to a shell wakes the run. Such
a wake is recorded as a `wake` host event, as any wake from standby is. A shell is not private
from the agent: it runs as the agent's user in the same VM, so the agent can see and signal the
shell's processes and read what the shell writes to disk. The guest protocol goes from 2 to 3. Port 1019 is below 1024, as amendment A1 requires of
every guest port, so only root can bind it in the guest. The host connects to it only for a
guest that said hello with protocol 3 or later; a guest on protocol 2 gets "This run's image is older than shell terminals. Start the run again to rebuild it." The
host still accepts the current guest protocol and the one before. Protocol 14. Reason: the owner
asked for shell terminals in the run's VM next to the agent's terminal (rulings J1 and J2 of
`docs/plans/m5-wave10-plan.md`).

## C36. The base image's state, and its build by the daemon (4 December 2026)

Protocol 15 (ruling K2 of `docs/plans/m5-wave11-plan.md`): `ImageSummary` gains an optional
`baseState` (missing, current, outOfDate, building) for base rows, and `listImages` lists a
base the daemon would build but has no version of as a missing row. A run start that finds
the base missing or out of date starts the base build in the daemon and waits for it. The
app builds the base through `buildBase`, also while a run is active; it no longer stops the
daemon to build (this replaces the app part of ruling S8 of `docs/plans/m6-plan.md`). No
schema key changes. Reason: in his real run of wave 10 the owner could not rebuild the base
while a run was active, and asked for the image to build by itself when it is missing or
out of date.

## C37. Saved settings of a run's project, and model and effort for one run (4 December 2026)

Protocol 16 (rulings L2, L3 and L8 of `docs/plans/m5-wave12-plan.md`).

- `runSettings(runId)` answers the run's settings as rows: the key, the value or the list of
  values, the level the value came from (default, global, agent, project, run), whether the
  key can be saved for the project, and the value the project file holds.
- `setProjectSetting(runId, key, value)` saves one key in the project's file. Only seven keys
  are accepted: `run.agent.model`, `run.agent.effort`, `run.vm.profile`, `run.vm.cpus`,
  `run.vm.memory`, `run.network.mode` and `run.filesystem.volumes`. Any other key is refused.
  The value is checked against the schema and the meaning checks before the file is touched;
  a value with a control character is refused. An empty value removes the key. The file is
  edited as text, as C33 does. A save is recorded as a `project-setting-changed` event with
  the key, never the value. A saved value holds from the next start or Resume.
- `run.agent.model` and `run.agent.effort` gain level R: `StartRunRequest` carries an
  optional model and effort that hold for that run only, under the same checks as C33.
- `listImages` answers an object with the images and the value of `images.autoRebuild`; the
  app starts a base build by itself only when it is true.

Reason: the owner asked on 4 December 2026 for a Settings tab per run, settings per project,
and every setting as a CLI flag.

Added after the review of the settings calls (4 December 2026): a value with a Unicode
format character (general category Cf, for example the bidi controls) is refused, except
U+200C and U+200D. A model or effort in `StartRunRequest` that is not valid for the agent
is refused at the request, not dropped at the start.

## C38. Further folders of the Mac in a run's VM (4 December 2026)

- New key `run.filesystem.volumes`: a list of at most 8 absolute Mac paths, levels P and R;
  CLI `-v --volume`.
- MC-2 is unchanged: the VM keeps its one share. Each folder is cloned into the run's share
  under `volumes/<n>` with the workspace's clone walk and bound in the guest onto exactly
  the Mac's path, read-only, `nosuid`, `nodev`. After the binds the guest binds
  `/mnt/share/volumes` read-only onto itself, so the agent cannot write the copies through
  the share. The share itself is mounted `nosuid`, `nodev`.
- The workspace and all further folders share one copy limit, and the free-space rule of
  ADR 0007 is checked before each copy.
- Refused, with a message that names the folder and the reason: the forbidden roots A8 by
  identity; a folder that is, lies in, or holds `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`,
  `~/.config/gcloud`, `~/.docker` or `~/.claude`; a folder inside the project folder, one
  that holds it, or two that overlap; a mount path under the guest's refused roots, which
  for further folders also include `/opt`, `/tmp` and `/var`; a folder whose identity
  cannot be checked.
- `.git` and the exclusions of `run.security.exclude` are left out.
- Guest protocol 4: the run message carries the mount list. A changed guest binary makes
  the base image out of date, so it is built again by itself (C36).
- Not built: writing back from a further folder (it needs a baseline and Apply per folder).

Reason: the owner asked on 4 December 2026 for folders of the Mac in the VM at exactly the
Mac's path.

## C39. Notice of a changed Mac copy (4 December 2026)

- While a run is active, also in standby, the daemon watches the Mac's project folder and
  the run's further folders and compares changed files with the run's baseline: size and
  time first, then content for files up to 1 MiB. `.git` and excluded paths are ignored. No
  git is needed. Symbolic links out of the folder are not followed.
- When something differs it records one `mac-copy-changed` event (source the host, trust
  host) with the count and at most 20 paths, at most once per 2 seconds. Paths with control
  or format characters are counted and not listed. A count of 0 says everything is back at
  the baseline.
- The notice changes nothing: it does not bring the change into the VM, and Apply's own
  conflict check stays as it is.
- Open: changes made before the watch starts are not seen.

Reason: the owner asked on 4 December 2026 to be told when the code or a further folder
changed on the Mac, with or without git.

## C40. The agent's copy to the Mac's clipboard, and the map's colours (4 December 2026)

- This changes ruling E75 (every OSC from the VM is removed). OSC 52 may now set the Mac's
  clipboard from the agent's terminal and from a shell terminal, under these limits: set
  only, a query is removed and never answered; valid base64 and UTF-8; at most 1 MiB
  decoded; control characters removed except tab, line feed and carriage return; format
  characters removed except U+200C and U+200D; plain text; only within 1 second after a
  left or middle mouse button was released over the program with mouse reporting on and
  without Option or Command; one write per such release; refused when the clipboard changed
  since that release. The bytes never reach SwiftTerm; every other OSC is removed as
  before. After a write the page shows "The agent copied N characters" for 3 seconds.
- Reason: Claude Code selects text itself and copies through OSC 52; with E75 the owner's
  selection said "copied" and nothing reached the Mac (his real run of 4 December 2026).
  Risk kept: a program in the VM can put text on the clipboard right after a click in its
  terminal; the note shows it.
- The token tables 4.2 and 4.3 gain `mapLand`, `mapBorder` and `mapDot`, used by the world
  map only, so that the land's border and the dots have at least 3:1 against what is
  behind them in light and dark.

## C41. Ports of a run's VM on the Mac (5 December 2026)

- New key `run.ports`: a list of at most 16 entries, each `guestPort` or
  `macPort:guestPort`, levels P and R; CLI `-p --port`. A Mac port below 1024 and two
  entries with the same Mac port are refused when the setting is saved or the run is asked
  for.
- The daemon listens on `127.0.0.1` and `::1` only, never on all addresses. When `::1`
  cannot be bound the port still counts as listening, and the state says so.
- The path into the VM is a new guest vsock port, 1018. The first frame of a connection
  names the guest TCP port. The guest dials `127.0.0.1:<port>` only, and refuses a port
  that the run message did not list. Guest protocol 5. With an older guest every port is
  reported as failed and the run still starts.
- A Mac port that is in use does not stop the run: the port is not forwarded, and the run
  gets a port state event with the port and the reason. To tell a port in use from one that
  was just closed, the daemon connects once to the loopback port and sends nothing.
- At most 32 open connections per run over all ports; one more is closed at once.
- Nothing of a forwarded connection is recorded or inspected, and every process on the Mac
  can reach a forwarded port. The Settings tab says both.
- The listeners live as long as the run's VM: closed at standby, stop and end, opened again
  at wake.
- A change holds from the next start or Resume. XPC protocol 17.

Reason: the owner asked on 4 December 2026 for ports from the VM to the Mac.

## C42. Firewall by domain, address, range and country (5 December 2026)

- `run.network.deny` (blocked domains) gains level R and CLI `-D --deny`.
- New key `run.network.blockAddresses`: IPv4 or IPv6 addresses or CIDR ranges, a union
  over the levels G, A, P and R, at most 256; CLI `-b --block`. A wrong form, and an
  address with a zone, is refused when it is saved. The key can only block; it opens
  nothing.
- New key `run.network.blockCountries`: ISO 3166 two-letter codes, levels G, A, P and R;
  CLI `-C --block-country`. The highest level that sets it wins, so the person can lift
  the default. The built-in default is `["KP"]`. A code the country table does not know is
  refused when it is saved.
- The daemon reads the country table (DB-IP Lite, CC BY 4.0) and turns the blocked codes
  into address ranges. They go to av-injector in control frames of their own before the
  start: at most 4096 ranges per frame and 200 000 in all, and the start frame names the
  count, so a missing frame is seen. When the table is missing and a country is blocked,
  the run does not start.
- av-injector decides, on the real address, after `netcheck.Guard` and before the dial:
  every resolved answer and every direct address, IPv4 and IPv6. An IPv4 address inside an
  IPv6 form (mapped, or behind the network's NAT64 prefix) is checked as that IPv4
  address. A blocked answer is dropped; when none is left the request is refused with the
  reason `firewall-address` or `firewall-country` and the country code. The record carries
  the reason. The check is a package of its own; `netcheck` is unchanged.
- What it cannot do, said in the Settings tab and the CLI reference: a domain rule does
  not stop a request to the address itself; the country of an address is that of the edge
  that answered, from a monthly table.
- Open: the NAT64 prefix is found through `ipv4only.arpa` and kept for one minute; on a
  network that gives no such answer, an IPv4 address behind NAT64 is not recognised.
- A change holds from the next start or Resume.

Reason: the owner asked on 4 December 2026 for a firewall by domain, address and country,
with North Korea blocked from the start.

## C43. Bypass hosts: TLS passed through without inspection (5 December 2026)

- This reopens a point of ADR 0006, which deferred TLS passthrough. `run.network.tlsPassthrough`
  becomes usable: the version gate no longer refuses it, it gains level R and CLI
  `-B --bypass`. At most 1024 host patterns. A pattern whose base is a single label
  (`*.com`) is refused.
- For a host of the list av-proxy does not end TLS. It reads the client hello, requires
  the SNI to equal the name the guest asked for, runs the policy on the name, and relays
  the bytes unread to av-injector, which dials the name through `netcheck.Guard` and the
  firewall of C42.
- Port 443 only. `deny` and the firewall win over the list. In allowlist mode the host
  must also be allowed. A switch to allowlist mode and the removal of a rule close an open
  bypassed connection that is no longer allowed.
- Nothing is injected into a bypassed connection. A rule for a bypassed host that carries
  a credential, a schema, or a limit of method, path, body or WebSocket is refused when
  the plan is made and when a rule is added to a live run: inside a bypassed connection
  nothing is read, so such a rule could not hold. A rule for the whole host with no limit
  stays allowed.
- The record is metadata only (name, address, bytes, time) with the reason `bypass`, one
  per connection, counted as "metadata only" in the coverage strip.
- Risk kept: a bypass entry is a raw tunnel to every name it matches, on the address that
  name resolves to. The Settings tab and the CLI reference say that a bypassed host is not
  inspected and gets no credential.
- A change holds from the next start or Resume.

Reason: the owner asked on 4 December 2026 for a list of hosts that bypass the proxy.

## C44. The context sizes may feed advice, and MCP servers are named (5 December 2026)

- This changes ruling H5 of wave 8 ("no name of a tool reaches the event", "must never
  decide anything").
- The size keys of a `context` event may feed suggestions shown to the person. A
  suggestion never becomes an action without a click, unless the `auto` level of its
  domain is `apply`; `apply` gets an amendment of its own before it is built. The sizes
  still never decide a limit, a policy or a cost. The warn and act marks use the exact
  tokens.
- A `context` event may carry, for each request, at most 32 entries: the MCP server name
  (the part between `mcp__` and the next `__`: ASCII letters, digits, hyphen and
  underscore, at most 64 characters), the count of its tool definitions and their bytes.
  A name with no second `__`, a longer name or a name with another character counts under
  the fixed group `other`, and so do the groups after the 32 largest. A server that is
  really named `other` shares that group. Still not carried: any description, schema,
  argument or content, and no name of a built-in tool.
- "Tools called" is counted from the `tool` events the trace already holds, not from a
  new field.
- A `context` event may carry `requestClass`: the value of the request header
  `x-claude-code-request-class` when it is exactly one of `main`, `subagent`, `workflow`,
  `compaction`, `auxiliary`; otherwise the key is absent. The gateway passes the header on
  unchanged.
- Both additions are what the agent says about itself. They are for display only. The warn
  and act marks look at every request, whatever its class, so an agent cannot hold a mark
  back by naming its requests differently. Nothing may drop or ignore an event because of
  its class or its server names.

Reason: the owner granted proposals P1 and P2 of `docs/plans/context-plan.md` on
5 December 2026. A server name is what the person configured, and a tool call already
carries its tool's name in the trace.

## C45. Context settings, the auto levels and the `advisor` event (5 December 2026)

- New keys: `run.context.size` (`auto` or 100000 to 1000000; levels G, P, R),
  `run.context.warnAt` (50 to 95, default 70; G, P), `run.context.actAt` (60 to 99, above
  `warnAt`, default 90; G, P), `run.context.atAct` (`notify`; G, P, R; `compact` and
  `pause` are refused until they are built). The context size reaches the agent as a
  launch argument that the agent definition names; an agent whose definition names none
  has no such control. The size is written as text: `auto` or the number in quotes. For an
  agent without the control, a number from the Global or the Project level is ignored
  with a note on the run (as C33); a number in the run's own request is refused. The
  argument is always a number the daemon formats itself.
- XPC protocol 18: `StartRunRequest.contextSize`, and limits on a row of the settings.
- New keys `auto.context`, `auto.memory`, `auto.model`: `off` (default) or `suggest`;
  levels G and P. `apply` is in the schema and refused until its own amendment.
  `auto.provider`: `rules` (default); `local-model` is refused until it is built.
- A new event kind `advisor` (source the host, trust host) for each step of a suggestion:
  `domain`, `provider`, `modelVersion`, `inputBytes`, `durationMs`, `suggestionId`,
  `result` (`shown`, `accepted`, `dismissed`, `applied`, `undone`, `fellBack`). It carries
  no content: no task text and no answer text.
- The daemon keeps one local record per suggestion: the signals as names and numbers, the
  candidate, the provider, the person's choice and the run's outcome. It never leaves the
  Mac by itself; export is the person's own action.
- XPC protocol 19: `reportAdviceStep` (a client reports `shown`, `accepted` or `dismissed`
  for a suggestion of a run; any other result is refused from a client) and
  `adviceRecords` (the records as JSON lines; the client saves them, the daemon writes no
  export file). The daemon gives a suggestion by its own rules before it records `shown`,
  keeps one `shown` per suggestion per run and at most 200 advisor events per run. The
  records of a deleted run are deleted with it. Schema migration 7 adds the kind
  `advisor` to the events table.
- "Compact now" and "Clear" type the agent's own command, named by the agent definition,
  into the agent's terminal, only while the run is Running and the agent's turn has
  ended.
- CLI: `--context-size` has no short form (`-C` belongs to `--block-country`, C42).

Reason: the owner's answers of 5 December 2026 to `docs/plans/context-plan.md` (its
section 10).

## C46. The MCP allowlist of a run (5 December 2026)

Ruling X11 of `docs/plans/context-plan.md`, stage 2.

- A new key `run.agent.mcp.allow`: a list of MCP server names, at most 32, each 1 to 64
  bytes of ASCII letters, digits, `-` and `_`. Levels P and R. Flag `--mcp-allow`,
  repeatable.
- Not set: Aviary adds nothing, the agent loads what it has. An empty list: no MCP server
  at all.
- The daemon reads the project's `.mcp.json` on the Mac at run start (bounded; the file is
  the project's own and is not trusted), keeps the servers whose names are on the list, and
  sends the result as a file of the agent's home. The agent definition's `context.mcpArgs`
  names it to the agent (for Claude Code `--strict-mcp-config --mcp-config={file}`, as one
  argument, so the switch cannot take the next argument as a second file). A name on the
  list that the project does not define gives a note, not a refusal.
- An agent definition without `context.mcpArgs` cannot limit its servers: with a list set,
  the start is refused in plain words. A list that is ignored would look like a limit.
- With a list set, the person's own agent arguments may not hold the definition's MCP
  switches; such a start is refused.
- Limit: the file lies in the agent's home, so the agent can change it; the agent reads it
  at start only. A layer the agent cannot write (`allowedMcpServers` in a root-owned
  settings file per run) needs a new guest message and a new image; it comes with stage 3.
- XPC protocol 20: `StartRunRequest.mcpAllow`. The guest protocol stays at 5.

Reason: the fixed overhead of every request is mostly tool definitions; fewer servers cut
it before the run starts. The agent's own switch is used, so no request is rewritten (X13).

## C47. Compact or pause at the act mark (5 December 2026)

Ruling X8 of `docs/plans/context-plan.md`, stage 2. It lifts the refusal of
`run.context.atAct: compact` and `pause` of C45.

- The act mark is the rule of the warn mark with `actAt`: the highest context tokens since
  the last compaction, of any request class, against the compaction size.
- The daemon acts only at the end of the agent's turn and only once per crossing; a
  compaction resets it. It never stops a turn and never rewrites a request.
- `compact`: the daemon types the compact command of the bundled agent definition, and
  nothing else, into the agent's terminal. It does so only while the run is Running, no turn
  is open, and no input waits unsent in the agent's terminal. Input counts as sent only when
  it ends with Enter; text typed during a turn and not sent still blocks the daemon after
  the turn ends. If input waits, the daemon does not type and records once per crossing
  that it held back.
- The end of a turn counts only when the newest context event is a turn end of a request
  whose class is `main`. A request without a class does not count, so a subagent's end
  never opens the door. If the class header does not reach the gateway, the daemon never
  acts (it fails closed).
- The daemon reads at most 200,000 events of a run to find the mark. In a longer run it
  does not act.
- `pause`: the daemon puts the run on standby, as Pause does.
- Every act is an `advisor` event with the suggestion id `passedActMark` and the result
  `applied`, or `fellBack` when it held back. A pause keeps its lifecycle event too.
- XPC protocol 20: `typeContextCommand` (a run id and `compact` or `clear`, never text). The
  daemon applies the same checks before it types, the main turn end included.
  `aviary context <run> compact` and `clear` use it (ruling X9, left open in stage 1).

Reason: the owner's answer of 5 December 2026 (section 10 of the plan): the person chooses
what happens at the mark; the default stays `notify`.

## C48. Sign-in per agent (5 December 2026)

Wave 14, `docs/plans/m5-wave14-plan.md`, rulings N1 to N13. Asked by the owner on
4 December 2026.

- The agent definition's `credentials` block (specification 12.1) is the one source of an
  agent's sign-in ways. Each choice has an `id`, a `title`, a `setup` (`paste`, or
  `hostCommand` with an argv and a `tokenPrefix`) and a `hint`; the slot has `hosts`. The
  daemon no longer holds a copy in code.
- Claude Code has two ways: `api-key` and `subscription` (the token of
  `claude setup-token`). Both keep the secret on the Mac (MC-4).
- Not built: the interactive login, a Console login, federation, Bedrock, Vertex and
  Foundry (a refresh token or a cloud key would live in the VM, or the request is signed
  over its body), and a gateway bearer token with another base address (it needs a model
  host the definition does not name).
- Each way has its own credential slot, `<slot>-<way id>`: `anthropic-api-key` and
  `anthropic-subscription`. The old slot `anthropic` still counts for the way whose header
  and format it has, while that way's own slot is empty. Nothing is moved or deleted.
- A new key `run.agent.signIn` holds a way's id, at the levels G, A, P and R.
  `aviary run --sign-in <way>` sets it for one run. The daemon refuses an id the agent's
  definition does not have, at the save and at the start.
- With no value the daemon takes the only way that has a secret; with several, the first in
  the definition's order. A named way without a secret refuses the start and says how to
  store one. A stored slot whose header or format is not its way's, or whose hosts are not
  all hosts of the definition, is refused: a secret is never sent under a header the way
  does not name.
- The rule's credential name stays `anthropic`. At the start the daemon maps it to the slot
  of the run's way. The placeholder, the rule host check and the injector do not change.
  The guest gets one sign-in variable, the chosen way's.
- XPC protocol 21: `StartRunRequest.signIn`, and `signInWays` (an agent id in; the ways with
  their slot, header, format, hosts, setup and state, and the way a run takes by default,
  out; never a secret or a placeholder). The guest protocol stays at 5.
- The app lists the ways in Settings and in the setup step. For a `hostCommand` way it runs
  the argv of the definition on the Mac in a pseudo terminal, never through a shell, with a
  short list of environment variables, and finds the token in the output by the
  `tokenPrefix` after terminal control codes are removed. The token stays in memory, goes to
  the daemon the same way as a pasted secret, and is cleared. The output is not logged. The
  paste field stays as the way back.
- The CLI gets `aviary sign-in [--agent <id>] [--way <id>] [--json]`: it lists the ways,
  runs the host command in the person's own terminal, reads nothing from its output, and
  then asks for the secret with no echo (C9).
- Left: the Test button of specification 12.7 (a new request path through the injector that
  needs a real key), and the model list question of roadmap decision R4 (no way built here
  is known to carry the account).

Reason: the owner asked that the person chooses the way to sign in, that Aviary runs the
setup itself, and that the way can be changed in Settings, in the CLI and for one session.
One slot with one header form could hold only one way at a time.

## C49. Managed settings per run, the hook set and reading the agent's files (5 December 2026)

Rulings X12 and P3 (reading only) of `docs/plans/context-plan.md`, stage 3, rulings S1 to
S10. It closes the "Limit" of C46.

- Guest protocol 6. The host accepts images of protocol 5 and 6. `ConfigureRun` gets
  `systemFiles`: files the guest writes as root under `/etc`, at most 4 and 8 KiB in all,
  not writable by the agent. It also gets `contextFiles`: the entries the run may read. A
  new image is built at the next run start.
- The agent definition's `context.managedSettings` names one file per run (for Claude Code
  `/etc/claude-code/managed-settings.d/50-aviary-run.json`). The daemon renders it at every
  start, also as an empty object, so an older file never stays in force.
- With `run.agent.mcp.allow` set, the file holds `allowedMcpServers` and
  `allowManagedMcpServersOnly`. The agent cannot change this layer. The file in the agent's
  home of C46 stays as the agent's start argument.
- A new key `run.agent.hookSet`: `none` or a set the agent's definition names in
  `context.hookSets`. Levels G and P. Default `none`. The daemon refuses a name the
  definition does not have, at the save and at the start. A set with an image of protocol 5
  refuses the start.
- The set `aviary-context` has one hook: after a tool call, output over 32 KiB is cut to its
  first and last 12 KiB with the line `[Aviary cut N bytes of this output]` between them.
  The hook is the guest program itself, runs as the agent and reports nothing to the trace.
  The set's text ships with the app (`Resources/hook-sets/<agent>/<set>.json`); a project
  cannot add a key to the root-owned file.
- Reading the agent's files (P3, reading only): the definition's `context.files` lists the
  entries (an id, a title, a base of `home` or `workspace`, a path, and whether it is a
  folder). A client names a run, an entry id and a file number, never a path. The guest
  reads in a child process with the agent's user, group and an empty environment, follows no
  symbolic link, goes at most three levels into a folder, lists at most 64 files per entry,
  and returns at most 256 KiB of a file together with its full size.
- The daemon treats every answer as untrusted: it checks it against the request, shows it
  as text only, removes control and direction characters, and puts no part of it in a log
  or an error text.
- XPC protocol 22: `contextFiles` (a run id in; the entries with their files and sizes out)
  and `readContextFile` (a run id, an entry id and a number in; the text, the full size and
  whether it was cut out). The app shows them in the Context tab; the CLI has
  `aviary context files` and `aviary context show`.
- Left: writing a file (P3 is granted for reading only), the report of compactions and
  subagent ends to the trace that X12 named (ruling S5: the trace has them from the
  gateway already).

Reason: point 6 of the owner's notes (to open each part of the context), and a limit on MCP
servers that the agent can change is not a limit. The agent's own hook and settings layers
are used, so no request is rewritten (X13).

## C50. The model on this Mac orders suggestions, and the `apply` level (5 December 2026)

Stage 4 of `docs/plans/context-plan.md` (section 10, part B) and the rulings A1 to A8 and B1
to B7 of `docs/plans/context-stage4-plan.md`. It opens two values that C45 kept refused.

- The version gate accepts `auto.provider = local-model` and `auto.context = apply`.
  `auto.memory = apply` and `auto.model = apply` stay refused: those domains have no rules.
- `auto.provider = local-model`: the language model that macOS ships (Foundation Models,
  macOS 26 or later) picks which of the rules' suggestions is shown first. It does nothing
  else. It writes no text that Aviary shows, sets no value and never applies anything.
- The model gets ids and numbers only: the ids of the suggestions the rules gave and their
  signals, at most 2000 bytes. No task text, no file, no path, no secret, no tool output.
- The model answers with one value of a closed list (the suggestion ids and `none`). The
  daemon checks the answer against the ids it sent. A wrong answer, an error, a model that
  is not available, or no answer within 8 seconds gives the order of the rules.
- Nothing leaves the Mac. The daemon uses the on-device model only and never names a cloud
  model.
- The daemon asks once per run and set of ids, at most 20 times per run; each call counts in
  the run's 200 advice steps.
- One `advisor` event per model call: provider `local-model`, the model version (the macOS
  version and build), the bytes sent, the time taken, the id picked, and the result `shown`
  or `fellBack`.
- `auto.context = apply`: at the start of a run the daemon may set the context size of that
  run. It reads the rules on the newest completed run of the same project and agent and
  takes the first suggestion that sets a size inside the agent's range.
- It applies only when all of this holds: the level resolves to `apply`; no person set
  `run.context.size` to a number at any level or in the start request; the agent has a size
  control; the person passed no size switch in the agent's arguments; the run is not a
  resumed one. It applies before the agent starts, never to a running agent. Anything that
  cannot be read, or an earlier run with more than 20,000 events to read, applies nothing
  and never fails the start.
- An applied size holds: when the earlier run started with an applied size that was not
  undone and its rules give no new size, the new run gets the same size again. Without
  this the size would flip between the applied one and the agent's own from run to run.
- The agent in the VM can cause a larger size for the next run, because the rules count the
  agent's own compactions. The size stays inside the agent's range and is at most twice the
  size the agent compacted at. The effect is cost, not access.
- An applied size is recorded: an `advisor` event with the result `applied` and a record in
  the advice ledger with the size. The app and the CLI show it with Undo.
- Undo works only on a size the daemon applied. It writes the result `undone` and, when
  `auto.context` is `apply` for the project now, sets it to `suggest` for the project. A
  level the person changed since then stays. The running agent keeps its size until it
  ends. The daemon's act at the act mark (C47) cannot be undone this way.
- A call of the model counts as a step also when the model is not available; the event then
  says `fellBack`.
- XPC protocol 23: `rankAdvice` (a run id in; the order, the provider and whether it fell
  back out) and `undoAdvice` (a run id, a suggestion id and a domain in; whether it was
  undone out). The CLI has `aviary context <run> undo <suggestion id>`.
- Left: `apply` for memory and the model, applying anything during a run, and a model that
  writes advice text.

Reason: the owner granted the `apply` level with the limits of section 10, part B, and asked
for the local model as a provider. A model's output is untrusted, so it only orders what the
rules already gave, and only the rules can change a run.

## C51. The faults of the owner's first test: sign-in, choices, Setup, sidebar (5 December 2026)

Changes spec 5.1 (the sidebar), ruling S1 of the preview, ruling P6 of M6b (the Setup steps)
and C48 (sign-in per agent). Plan: `docs/plans/premium-plan.md`, phase A.

- `aviary sign-in` runs the host command of a way in the terminal's foreground process
  group, with only descriptors 0 to 2. A command that draws in the terminal is no longer
  stopped.
- At a terminal, `aviary sign-in` shows the ways as a list: the arrow keys move, Enter
  chooses, Esc leaves, a number chooses at once. Not at a terminal it prints the list as
  before. `--way <id>` stays.
- Sign-in in the app is one flow. The command runs in the terminal view with one "Cancel"
  button. A token is stored without a second press when the command ends with status 0, or
  when a token was read and no output came for 1.5 seconds; the longest token of that run is
  taken. An end with another status stores nothing. Then the terminal closes, its screen is
  erased, and the row reads "Signed in with <way>" with "Sign out". The store call has a
  limit of 30 seconds. "Paste a token instead" opens the one field; it is never shown
  together with the terminal.
- Setup has a first step "Choose your agent". The image step and the credential step cannot
  start before it. The choice is kept in the app's preferences (`aviary.setup.agent`); a
  setting for the default agent of new runs comes with the second agent.
- The sidebar holds Dashboard, Runs, Review, Images and Settings. The group "COMING SOON"
  and the pages Gateway and Timeline leave it. The gateway itself does not change; its page
  had nothing to show. A page over all agents returns in phase C of the plan.

Reason: the owner's first test of the stage 4 build. The person's confirm before a token is
stored is replaced by the rule above, after an independent review: the command and the token
prefix come from the agent's definition, and a cut or an example token must not be stored.

### C52. The request schema follows Claude Code 2.1 (spec 7.9; C12)

Found by the owner on 5 December 2026: a run in `allowlist` mode refused Claude Code 2.1.332
with `field context_management (unknown field)`, which Claude Code shows as "Please run
/login". The sign-in was not at fault.

Change: `anthropic-messages` allows `context_management`, `temperature`, `top_k` and `top_p`
(the last three as numbers); `anthropic-count-tokens` allows `context_management`. Both name
`mcp_servers` as a denied field. `checkedOn` is 5 December 2026.

Reason: `context_management` tells the model host which old tool results and thinking to
drop; it names no host and starts no tool on the server. The sampling fields are numbers.
`mcp_servers` makes the model host call a server the request names, a way out that passes no
rule of Aviary, so it is refused by name and not as an unknown field. Amendment C12 (open
mode) stays until the rule `anthropic-account` exists.

### C53. A credential that is a link to the sign-in of the agent's program on this Mac (spec 7.5; C47)

Found: the owner signed in with the pasted token of `claude setup-token` and asked why
Aviary does not use the sign-in that Claude Code already keeps in the Keychain of this Mac.

Change: a sign-in way may be a link (`link` in the agent definition; for Claude Code the way
`claude-code-mac`). Aviary then stores a marker in the slot, never the token. At the start of
a run the daemon reads the item of the program (generic password, service
`Claude Code-credentials`, the account of the daemon's user, the login keychain only) and
takes the access token and its expiry. The token lives in memory, goes to the gateway as any
other credential and is wiped with it. The XPC protocol is version 24.

Limits:

- Only services named in the code may be read, whatever the caller passes.
- Aviary never reads, keeps or uses the refresh token. The parser skips it byte by byte.
- The read at the start of a run never shows a macOS prompt. If macOS refuses, the run does
  not start and says so. Only choosing the way may prompt.
- An item over 64 KiB, a key with a backslash, a duplicate key, or a token with five minutes
  or less left is refused. For the last the message asks to open Claude Code once.
- The marker cannot be stored through `setCredential`, and a slot that holds a marker without
  a link way does not start a run, so the marker never leaves the Mac as a token.

Reason: one sign-in for the owner, and no second long-lived token on disk. Reading a secret
of another program is narrow by design: one item, one field, at the start of a run.

Not exercised: the real Keychain. Whether the read without a prompt works on an item that
Claude Code made is for the owner's test (test plan, section 29).

### C54. The control frame `set-credential` (spec 10.7; C53)

Found: the token of a linked sign-in (C53) lives a few hours, and the injector takes its
credentials once, in `injector-config`. A long run would lose its sign-in.

Change: after the start the daemon may send `av-injector` the control frame
`{"version":1,"type":"set-credential","body":{"slot":"<name>","secret":"<value>"}}`. It
replaces the secret of one slot. The slot must be one that `injector-config` named, and the
secret passes the checks of a secret there; a refused frame fails the run. Hosts, header
form and rules of the slot do not change. `av-proxy` and `av-netstack` refuse the frame.
The injector keeps the last 16 replaced secrets of a run and masks them in answers too, so
an answer that echoes an old secret after a swap does not reach the VM. All of them are
wiped at the end of the run. The daemon reads the linked item again five minutes before the
token ends and sends the frame when the item holds a newer token.

Reason: one narrow frame keeps the rule that a second `injector-config` is an error.

Known limits, as before this change: the copies of a secret in a request and in the
decoder's string are not wiped by the program.

### C55. The look of the app: the frame of the design refresh (spec 4.1 to 4.5, 5.1; C40)

Found: the owner asked for a modern, premium look in the family of Preen (premium plan,
rulings G1 to G12). The specification fixes several values of the old look.

Change, as `docs/plans/design-refresh-plan.md` describes it:

- Radius (4.3): card 16 (was 10), pills and tab pills a full capsule (was 8), rows and
  fields 10, badge 5 as before.
- Type (4.4): new styles `pageTitle` (26, semibold, rounded) and `pageSubtitle` (13,
  secondary); `metric` is rounded bold. The other styles stay.
- Colour (4.1, 4.2): new colours `glow`, `edge`, `sidebarTint`, `rowHover`, `selection` and
  12 category tints. A tint names a category, never a status. The status colours stay. The
  kinds of the context meter take category tints.
- Spacing (4.5): content padding 24 (was 20), card gap 16 (was 12). Row heights stay.
- Motion: 0.18 s for hover and selection, 0.3 s for rise-in; none with Reduce Motion.
- Sidebar (5.1): pages in groups with a small header (WORK, ENVIRONMENT; phase C adds ALL
  AGENTS), a coloured tile per row, Settings pinned at the bottom. Closed, the sidebar is a
  rail of tiles, 48 pt wide.
- Controls: buttons are pills with a busy state, toggles are capsules, every field and
  picker has a border, an action ends with one line in the tone of its result.
- Session panel: model, context use and effort on top; effort as a bar from green to red
  with blue in the middle; the other settings in closed groups.
- Map (C40): the 1 pt border of the land is gone; places are glowing points that breathe
  while the run is live, with a label on hover.

What stays: the content of the Timeline, Trace and diff rows, the row heights, the status
colours, every text of an action and every accessibility label.

Reason: one frame for both apps; the content stays the product.

Not exercised: the live window (materials, hover, motion, Reduce Motion, focus rings) and
VoiceOver. They are in the owner's test plan.

### C56. The call `allEvents`: the events of all runs (spec 10; premium plan C1)

Found: the pages for all agents (Activity, Network) need the events of every run in one
list. The protocol had the events of one run only.

Change: protocol version 25 adds the read-only call `allEvents`.

- Request `AllEventsRequest`, every filter optional: `from` and `to` (microseconds,
  inclusive), `agentId`, `projectId` (1 to 128 bytes each), `kinds` (at most 32),
  `networkOnly` (the kinds `net`, `dns`, `blocked`), `limit` (default 200, at most 500),
  `cursor` (at most 256 bytes), `totals`.
- Answer `AllEventsPage`: `items`, newest first, each with the `event` in the form of the
  call `events` and the run's `agentId`, `projectId` and `title`; `nextCursor` or none;
  `totals` on a first page that asks for them.
- A total `AgentTotals`: `agentId`, `runs`, `requests` (the count of `net` events),
  `inputTokens`, `outputTokens`, `costUsd` (sums over the `context` events; absent when no
  event carried the value). Totals follow the time range, the agent and the project, not
  `kinds` or `networkOnly`. Cache tokens are not part of them.
- The cursor names the last event of a page and holds a fingerprint of the filters. A cursor
  that does not parse, belongs to other filters or names no event is refused; the answer
  does not echo it. An unknown agent or project gives an empty page.
- The daemon checks the request again in the store, binds every value as a parameter and
  keeps the byte cap of `events` for a page.

Reason: one paged query in the daemon, not one call per run from each client.

Known limits: the table has no index on the time of an event, so a page scans it. Unknown
fields of the request are accepted, as in the other requests.

### C57. `aviary credential remove` asks before it removes (premium plan D3)

- At a terminal the command shows a choice with No first, so Enter alone removes nothing.
  Esc and Ctrl-C also remove nothing.
- Without a terminal it removes nothing and names the flag. `--yes` removes without asking.
- This is the one confirm for every delete of the CLI (`Forms.confirm`).

Reason: a delete of a secret cannot be undone, and the app asks before the same step. A
script that removed a credential before must now pass `--yes`.

### C58. Images per agent and golden images made by hand (spec 8.2, 8.9, 13.10, MC-2; premium plan E)

Found: rulings G6 and G7 ask for one base image per agent and for golden images that the
person prepares by hand in a VM, per project path and agent. The code already uses "golden
image" for the project image built from the `image` section, and MC-2 gives a build VM no
share.

Change:

- Every base image belongs to one agent. Old base rows without an agent get `claude-code`
  (migration 8); no image is rebuilt.
- A new kind of image, called "golden image" on screen and `CustomImage` (`cimg_`) in code:
  table `custom_images`, folder `images/custom/<id>/`, versions `v0.MINOR.PATCH` from
  `v0.0.1`, one optional tag per minor series (`^[a-z0-9][a-z0-9._-]{0,31}$`, no `..`), at
  most 20 versions per project and agent, deleted only by hand.
- A golden image is used only when the run's project id and the project's canonical path
  both match the image. Order at run start: `--image-tag`, the version pin, the project's
  choice (newest, a tag or none), then the project image, then the base.
- A new VM role, the image session. It is a build VM that may have a share: the isolated
  workspace copy of the project, mounted at the project path. MC-2 now reads: a build VM has
  no share, except an image session, whose share is a copy that is never applied back and is
  unmounted and checked absent before the disk is sealed.
- In an image session the shell runs as `root` and no agent starts. Runs still use `agent`.
- Before the seal the guest lists known credential files by path and checks that `agent` has
  no sudo and that no other user has uid 0. Found files block the save until the person
  confirms; a sudo fault always blocks it. The sudo check also refuses a sudoers rule for a
  group `agent` is in, an include of a path outside `/etc/sudoers.d`, and membership of a
  group as good as root (gid 0, `root`, `wheel`, `sudo`, `admin`, `docker`, `lxd`, `disk`,
  `shadow`, `kmem`).
- Because the session shell runs as `root`, these checks catch mistakes, not an attack from
  inside the session: a process started in the session can undo them. The person who prepares
  a golden image is trusted for its content, as for anything they ran in the session. The host
  trusts a session for nothing else.
- XPC protocol 26: `listCustomImages`, `startImageSession`, `imageSessionStatus`,
  `openImageSessionShell`, `createCustomImage`, `cancelImageSession`, `renameCustomImageTag`,
  `deleteCustomImage`, `setCustomImageChoice`; `StartRunRequest.imageTag`. The guest protocol
  version is raised for `configureSession`.
- CLI: `aviary image golden new|edit|list|tag|delete` and `aviary run --image-tag`.

Reason: the owner asked for tools set up once per project without a config file. A copy on a
share, never on the disk, keeps the project out of the image.

Known limits: the credential check knows a fixed list of paths and cannot find a secret
elsewhere. One session at a time. The choice is kept in the daemon database, not in the
project's config file.

### C59. Codex as a second agent, with an API key only (spec 7.9, 9, 13.10; premium plan F)

Found: the owner asked for Codex next to Claude Code. The code names Anthropic in the rules
table, the decoder choice and the session finder, and `{effort}` can only be a whole argument
(C33). The facts are in `docs/agents/codex-facts.md`.

Change:

- Sign-in: Codex has one slot, `openai`, with one way, `api-key` (env `OPENAI_API_KEY`, header
  `Authorization`, format `Bearer {secret}`, host `api.openai.com`). The VM gets a
  placeholder and the gateway swaps in the key. There is no ChatGPT sign-in: the store holds
  the refresh token next to the access token, tokens rotate, there is no access-only token,
  and the ChatGPT backend is not a documented API. `allowedHostKeychainItems` stays at the
  Claude Code item. `codex.json` has no `hostKeychain`, `hostCommand` or `importFromHost`.
- Effort: `placeholderArgs` also accepts one element of the exact form `<key>={effort}`, where
  `<key>` matches `^[a-z][a-z0-9_.]*$`. The value must still be valid for
  `AgentModelValue.isValid` and be in `effortLevels`. `{model}` keeps the whole-element rule.
- Rules: `AgentRules.builtIn` becomes a table keyed by rule id: `anthropic-messages`,
  `anthropic-count-tokens` (`POST /v1/messages/count_tokens`) and `openai-responses`
  (`POST api.openai.com/v1/responses`, 32 MiB, no WebSocket). The table names providers, not
  agents. A new schema `openai-responses.request.json` checks `input`, `instructions` and
  `responses-tools`. Server-side tools (web search, file search, code interpreter, mcp, image
  generation, computer use) and `background`, `conversation` and `prompt` are denied.
- Decoder: the gateway picks the decoder by the schema id of the rule, not by host. The
  lexer and SSE reader move to `gateway/internal/streamread`. A new package
  `gateway/internal/openai` decodes Responses traffic into the trace contract. Encrypted
  reasoning is never stored, only its byte count. An unknown event becomes an `unrecognized`
  note. A Chat Completions decoder is not built.
- New definition key `launch.sessionLayout`: `claude-projects` (default) or `codex-rollouts`
  (`.codex/sessions/<yyyy>/<mm>/<dd>/rollout-<stamp>-<uuid>.jsonl`, six parts, fixed digit
  widths, a canonical lowercase UUID). The session finder reads the layout from the
  definition. The `timestamp` key of the last line is a guess, check in a VM. If it is not
  found, no id is taken.
- The OpenAI key rides only on a rule with the `openai-responses` request schema. A run whose
  plan puts the `openai` credential on any other rule (bundled, from `run.network.allow`, or
  made by open mode) is refused at run start, before any VM work. In open mode (C12) the
  Codex rule keeps its schema, method and path; other paths of `api.openai.com` and other
  hosts get no credential. The Anthropic credential is not changed.
- Codex is enabled by default (spec 5.16); the version gate refuses only agents without a
  bundled definition. A run of an agent whose `agents.<id>.enabled` is false is refused at
  run start.

Reason: the owner wants a second agent, and a Codex sign-in through ChatGPT cannot keep the
rule that Aviary never reads a refresh token. One table per provider keeps rules free of
agent names.

Known limits: several Codex key names and hosts are guesses until a VM check (see the facts
file). The model list is not confirmed. When the stored OpenAI key is wrong, OpenAI answers
401 with a partly masked copy of it, and the VM gets that body as sent; the key shown is the
refused one.

### C60. The run list shows one row per chain of resumes (spec 13; premium plan G-7)

The run list shows one row per chain of resumes, not one row per run. The row is the newest
run of the chain, with its state and how many runs the chain has. Opening the row opens that
run. The run page has a menu to open the earlier runs of the chain.

Reason: the owner's test of phases A to C showed that each resume added a row, so one piece of
work filled the list.

`RunSummary` gets an optional `resumeOf`, so the XPC protocol is now 27. A reply without the
field still decodes. The stored runs and the storage schema do not change.

Known limits: search, filter and pin follow the newest run of a chain only.

### C61. The preview notice shows only for an open network, and the window may be narrower than 1024 pt (C4; ruling S3 of the M6 plan; spec 4.5)

Part 1. Amendment C4 and ruling S3 (`docs/plans/m6-plan.md`) said the preview does not keep the
product's main security promise and must say so on its first screen. That rule is retired. The
app no longer shows a "Preview build" notice all the time. The Dashboard shows an "Open network"
notice only while an active run has an open network. The run's network mode decides: the mode of
the configuration, `--net open`, or a live switch. The profile name decides only when a reply
from an older daemon has no mode.

Reason: commit a8c1818 put the gateway in every run path, and the VM gets only placeholders in
place of keys. The review `docs/reviews/preview-banner-review.md` checked each path: the VM
network device, run start and resume, keys in the guest, linked sign-in, both agents, base and
golden builds, Debug builds and the preview root. Each one goes through the gateway or keeps the
key on the host. The old words were false for the build that `make app` makes.

`RunSummary` gets an optional `networkMode`, so the XPC protocol is now 28. The daemon fills it
from the run's mode and the last live mode change. A reply without the field still decodes, and
an unknown mode reads as absent. The stored runs and the storage schema do not change.

Known limits that stay (review notes N1 to N4): `run.env` values pass to the guest as written;
further folders and files given to a run may hold credential files; bypass hosts are raw tunnels
with metadata records only; a Debug build accepts any XPC peer of the same user.

Part 2. The main window's least width is 777 pt, not the 1024 pt of spec 4.5. The sidebar
collapses to its rail of icons, and the run page narrows its run list or closes the older side,
so the pages still fit. The numbers (`apps/Aviary/Features/Shell/SidebarLayout.swift`): the rail
is 48 pt; the least page width is the panel (240 pt), a separator (1 pt) and the run's least
width (488 pt: the tabs' 440 pt and three gaps of 16 pt), so 729 pt; 48 + 729 = 777 pt. The open
sidebar is 220 pt and shows again once the window has room for it and the page.

Reason: a fixed 1024 pt kept the window from a half-screen place on a small display, and the
rail removes the need for it.

### C62. The CLI sign-in reads the token itself, and `run` offers the sign-in (spec 7.9, 9; C51; first test, points 3, 4 and 5)

`aviary sign-in` runs the way's command (for Claude Code: `claude setup-token`) in a terminal of
its own with at least 200 columns, copies the output to the person's terminal, and reads the
token with the reader the app uses (`TokenCapture` in AviaryKit, one copy for both). It stores
the token when the command ends with status 0, or when a token was read and 1.5 s without
output followed (C51). The token is never written to a file, a log, an error or a description.

Pasting stays as the fallback. The prompt keeps what was typed before it (`TCSANOW`, not
`TCSAFLUSH`), skips empty lines at the start and joins a token the terminal wrapped.

At a terminal, `aviary <agent> run` with no sign-in asks "<Agent> has no sign-in. Sign in now?".
On yes it runs the same sign-in and starts the run once more, one time only. Without a
terminal, or on no, the old failure and exit status stay.

A CLI menu collapses to one line after a choice: the question and the choice.

Reason: the owner's first test. The sign-in failed in the CLI with "the secret is empty" while
it worked in Settings, and a run without a sign-in only failed.

Not exercised: a real `claude setup-token`, the real Keychain. The protocols and the storage
schema do not change.

### C63. Every build reads the Claude Code sign-in of this Mac, the preview too (C51, C55; first test, point 4; owner's yes of 6 December 2026)

`KeychainScope` gets a fact of its own, `readsHostSignIn`. It is true for the real root
(`~/.aviary`) and for the root that is exactly `<real home>/.aviary-preview`. A temporary
root, a path with `..`, a symlink and a linked home never qualify. The build kind is not part
of the condition: the owner said every build may read it. The service prefix of stored secrets
does not change, and Aviary still reads the access token only, never a refresh token.

Reason: the installed app is the preview build, and there the link way answered "This Aviary
uses a test folder".

Known limit: an `AVIARY_ROOT` set to exactly the preview path qualifies, as one set to
`~/.aviary` already did. The review of this change did not count it as a hole; no test may use
either path.

### C64. Interface rulings of the first test (spec 4, 13; first test, points 6, 10, 15 and 21)

- "Open Aviary" closes the Setup window.
- The raven mark is one image of 512 px.
- Review sits in the "All agents" group, above Activity.
- An Activity row shows the agent kind and the session name as chips.
- The review window names the project. After a full apply it closes, and a notice with Undo
  and "Open review" stays for 30 s; the Review row keeps Undo.

- Setup has three steps and builds no base image; the first run of an agent builds its image.
  The step "Connect agents" lists every agent of the catalog. The person connects one, several
  or none; connecting is where the sign-in way is chosen (first test, points 1 and 22).
- Settings has four tabs: General, Credentials, Network, Data. Credentials holds one
  collapsible group per agent, with "Connect", and "Disconnect" that asks first (point 9).
- An Activity row looks like a Timeline row and opens the same detail (point 10).
- In a run's Network tab, hovering a row highlights it and rings its place on the map without
  moving the map (point 13).

Live sets in Review are added here when they are built.

### C65. A third network mode, `blocked` (spec 10.3, 10.6; rulings E44, C12; first test, point 7)

`run.network.mode` takes `blocked` beside `allowlist` and `open`. In `blocked` the VM reaches
only the service hosts of the run's own agent: the agent's built-in rules. Every other host is
refused, also through CONNECT, a raw tunnel of the bypass list, a rule of the project, and DNS
(other names get no answer). An Allow given while the run is blocked is refused. A switch to
`blocked` closes every open connection the agent's rules do not allow, and every raw tunnel.
A switch that fails closes the gateway; it never falls back to a wider mode. An agent with no
rules reaches nothing.

The app's picker says "Blocked: only <agent>'s own service", and the CLI takes `--net blocked`.
The mode can be changed during a run, as the other two.

The XPC protocol is now 29. A payload of protocol 28 still decodes, and an unknown mode is
refused in a request. The guest protocol and the storage schema do not change.

Reason: the owner wants a run that can talk to its model and to nothing else.

Reviewed before the commit (read only): no path to another host was found. Not exercised: a
real VM.

### C66. "Allow all" is the default permission mode, and a run records the mode it started with (spec 7.9; first test, point 8; owner's answer of 6 December 2026)

`run.agent.skipPermissions` is true by default. The sandbox is the boundary, so the agent does
not ask for each action unless the person turns that on. A run records the permission mode it
started with, and the session panel shows it as "Started with", beside "Next start".

The live sync with the agent's own mode (shift+tab in the agent changes the panel, and the
panel changes the agent) is not built yet. It needs three facts from a real agent in a VM:
whether the hook input names the permission mode, how shift+tab cycles the modes with and
without the skip flag, and what shows that the agent is idle. This amendment is extended when
they are known; the guest protocol stays 7 until then.

### C67. The Network page lists hosts, loads by page and fills the map (spec 13; first test, points 11, 12 and 15)

The Network page of all agents shows the newest 20 rows first and loads more on scroll. A row
is one host, with a small timeline, the total bytes, the count of requests and the last time
seen. The map shows the places of the loaded rows; hovering a row rings its places. A click
opens a sheet for the host: a map, every request of the host in pages, the detail of a
request, and its place on hover.

The map was empty because an exchange event carried no address. The daemon now fills the
address of a request from the connection record of the same run and host.

A change of a run that is still going shows in the Review list while the run goes on, marked
Live, with Apply disabled and a short reason, until amendment C68 is built.

The XPC protocol is now 30 (a request for hosts and for the requests of one host). The storage
schema is now 9: one index, `events_kind_ts`. The guest protocol does not change.

Not exercised: a real daemon, real scrolling and hover in the app.

### C68. Apply to the source at a turn end, while the run goes on (changes C21; first test, point 14; owner's answer of 6 December 2026)

C21 said a live change set cannot be applied before the run ends. The owner wants to apply
it while the run goes on. A live change set can now be applied to the project source when a
turn has ended and the agent waits for input.

- The daemon keeps one turn gate per run. An apply is refused while the agent works, and when
  the set on screen is older than the last turn end. Only one apply of a run writes at a time.
- While an apply writes, input to the agent waits. A submitted line marks the run as working
  at the moment it passes the gate, so an apply cannot start between the line and the turn.
- After an apply the daemon moves the base of the applied paths, so the next live set shows
  only what the agent changed after it.
- Finish of a half-done live apply goes through the same gate.
- Undo of a live apply works while the run goes on and no listing or apply is under way.
  After the run has ended it is refused, with a message that says to change the files back by
  hand or with version control. Reason: the base of an ended run cannot be moved back, and an
  Undo there would lose the agent's work from the next set.
- The Review window and the Changes tab follow the run's trace: Apply turns on at a turn end
  and off when a turn starts. "Stop and review" is not built; the owner refused it.

Known limit: a submitted line that starts no turn keeps Apply off until the next turn ends.

The XPC protocol is now 31. The guest protocol and the storage schema do not change.

Not exercised: a real VM, a real agent, a real daemon and the running app.

### C69. Model "Auto": Aviary picks the model at start (spec 7; rulings C33, C37, A1; first test, point 17)

`run.agent.model` accepts `auto`, and `auto.model` accepts `apply`. With either, the daemon
picks the model when a run starts.

- The candidates are the models of the agent's definition. The definition gives no cost
  order, so the order of its `models` list is used, and Auto picks no model above the
  project's default model.
- The rule pick comes from the project's history: model, effort, tokens, finished or not.
  With no history and no prompt it is the definition's first model.
- When a prompt is given and `auto.provider = local-model`, the model on this Mac picks one
  candidate from the first 2000 bytes of the prompt, within 8 seconds. Its answer counts only
  when it equals a candidate exactly; anything else falls back to the rule pick. Trial S17:
  it always answers a candidate, in about 0.35 s, but sorts tasks poorly (9 of 10 samples
  went to one model).
- The task text is its own field of the start request (XPC protocol 32). The daemon passes
  it to the agent as the definition's `launch.promptArgs` say, as one argument after `--`.
  It holds the guest's rule for an argument: at most 1024 bytes and no control character.
  The text is stored in no row, event, log line or error.
- One `advisor` event (domain `model`, result `applied`) names the model and the reason.
  The run's settings show both.
- The model never changes inside a run. A resumed run keeps the model of the run it continues.
- An agent with an empty `models` list (Codex today) refuses `run.agent.model: auto`;
  `auto.model: apply` has no effect for it.
- `aviary <agent> run --model auto --prompt ...` works the same way.

Not exercised: the model on this Mac at a real run start, the history of real runs, a real
VM and the app on screen.

### C70. Context size: three choices (rulings C45, C50, X5; first test, point 18)

No new mechanism. The size control offers "Agent default" (the value `auto`), "Aviary decides
(from the last run)" (it writes `auto.context = apply` for the project and leaves the size
at `auto`), and a number. The size holds from the next start. An agent without size keys in
its definition (Codex today) shows "Not available for this agent". Leaving "Aviary decides"
sets `auto.context` to `suggest`.

Not exercised: the app on screen.

### C71. MCP servers of this Mac in a run, and a Context page (rulings C46, C48, C49, C53; first test, point 19)

The owner granted three things: Aviary may read the MCP entries of the Claude Code user file
and of the Codex user file on this Mac, a secret of a copied server may enter the VM, and
the VM may reach an MCP server on the Mac's loopback.

- Config: `mcp.servers` names a server and its way: `off` (the default), `copy` or
  `connect`. The CLI is `aviary mcp list` and `aviary mcp set <name> --way`. The app has a
  Context page in the sidebar, and Setup points to it.
- Reading: the daemon reads only the MCP entries, with bounds (the Claude Code file up to
  16 MiB, at most 64 servers per file, bounds per entry). A list shows names only: the
  server, its kind, the command name, the host and port, the names of env keys and headers.
  No value of an env key or a header leaves the daemon in a list, a log or an error.
- `copy`: the entry goes into the run's MCP file in the VM. A header of an http server does
  not enter the VM; the gateway injects it for that host. A server with more than one header
  is refused, because a gateway rule carries one credential. Env values, arguments and a URL
  query do enter the VM and every list marks them "visible to the agent".
- `connect`: only for a server on the Mac's loopback. The VM reaches it as
  `mac.aviary.internal:<port>`. The gateway forwards that name only in network mode
  `agent-mcp`, only for the listed ports, as plain HTTP with no upgrade, under the rule
  `mac-loopback-<port>`. It records each exchange, follows no redirect, bounds the request
  and the answer, refuses ports under 1024, and closes these streams when the mode is left.
  The rule id prefix `mac-loopback-` is reserved. Aviary never changes a run's network mode
  by itself: a connected server outside `agent-mcp` gets a note and is not reachable.
- The project's `.mcp.json` keeps the rule of C46: only the servers that
  `run.agent.mcp.allow` names are added. With `allow` unset and a Mac server on, no server of
  the project is added and a note says so. On a name clash the project's server stays and
  the Mac's server is left out with a note.
- A server the reader refuses does not stop the run; the run starts without it and names the
  reason.
- A start request's prompt is refused by the daemon when the guest would refuse it as an
  argument (C69).

XPC protocol 34.

Not built: the "Defaults" part of the Context page, and a check that a copied program exists
in the image. Not exercised: the real user files of Claude Code and Codex (their shape is
assumed from fixtures), a real VM, a real agent, a real MCP server and the app on screen.

### C72. A Memory page, links between projects and proposals (first test, point 20)

- Reading: the daemon reads the memory files out of a project's sealed agent state,
  read-only and bounded. It follows no link out of the state. A path with a control
  character and a file over the bound are left out or cut, with a note. Memory text is
  written by an agent: the app shows it as plain text and the CLI makes it safe to print.
- Links: a person may link projects so that they share one notebook. Each project that
  joins must be confirmed. The oldest link of a project wins.
- Proposals: at its end, a run of a linked project offers its memory changes as proposals.
  Nothing enters the notebook without an accept by a person. An accept names the text the
  person saw; a proposal that changed since is refused. When a project leaves a link its
  open proposals are closed. A refusal can be undone while the project is still in the link.
- The copy: at run start a linked project's run gets the notebook as a read-only copy, cut
  to the guest's bound for a system file. Only on Aviary's base image: a custom image or a
  project image may hold its own memory file, so the copy is left out there with a note. A
  failure to copy or to offer never stops a run or its end. Nothing in the VM copy comes back
  by itself.
- The app has a Memory page in the sidebar. The CLI is `aviary memory` with `list`, `show`,
  `link`, `unlink`, `proposals`, `accept`, `refuse` and `undo`.

Storage schema 10 (`memory_links`, `memory_proposals`). XPC protocol 35.

Not exercised: a real VM, a real run end with a real agent's memory, the real daemon and the
app on screen.

### C73. Live permission mode of the agent (ruling C66, tier 2; first test, point 8)

The run's page shows the permission mode the agent is in now, and a change in the page
reaches a running Claude Code agent.

- The guest has `aviary-guest hook report-mode`. It reads the hook input (bounded), takes
  `permission_mode` and sends it to the daemon. It accepts only `default`, `acceptEdits`,
  `plan` and `bypassPermissions`. Anything else sends nothing. It always exits 0, so it
  never blocks the agent. Guest protocol 8; a guest of protocol 6 or 7 still starts a run,
  without the report.
- The daemon registers this one hook for every Claude Code run on a guest of protocol 8 or
  later, also when `run.agent.hookSet` is `none`. It is left out silently when the run has
  no managed settings to write, and with a run note when the settings would pass their size
  bound. Codex gets nothing.
- The daemon keeps the reported mode in the run's summary and writes a "Permission mode"
  event when it changes. The events are marked as the agent's word, at most 64 per run, then
  one event that says further changes are not recorded. A report from a stopped run, from a
  guest of protocol 7 or lower, or with a value outside the four modes is refused. A report
  never changes the project file or the mode of the next start.
- A live set types only shift+tab (`ESC [ Z`), at most 3 presses, only while the agent is
  idle, counted from the last reported mode along the cycle `default`, `acceptEdits`, `plan`
  and, only when the session started with the skip flag, `bypassPermissions`. The daemon
  never says the set worked: the page shows "waiting for the agent to confirm" until the
  next report or turn end, then the mode the agent reports. Refused: while a turn runs,
  before any report, while an earlier set still waits, a mode outside this session's cycle,
  and Codex ("applies at the next start"). The project file is still written for the next
  start.

XPC protocol 36. Guest protocol 8.

Not verified in a VM (spike S8 was not run, since no agent sign-in is in Vault): that the
hook input carries `permission_mode` at every hook, also at Stop; the order of the shift+tab
cycle with and without the skip flag; that a press while idle changes the mode. When one of
these is wrong the page shows the tier 1 wording or the mode the agent really reports; it
never types more or other bytes.

### C74. A guide for Claude Code, and a smaller subagent model with Auto (owner's request, 6 December 2026)

Reason: the owner asked that the agent knows where it runs, that Auto also teaches it the habits
that cut tokens, and that Auto picks a model for subagents (`docs/plans/model-usage-plan.md`,
points 1 and 4 to 7).

- Every Claude Code run on Aviary's own image, with a guest of protocol 6 or later, gets a short
  note in its managed memory (`/etc/claude-code/CLAUDE.md`, root-owned): it runs in an Aviary
  VM, the project folder is shared, the network goes through the gateway, and a block is asked
  for, not worked around. A run whose model Auto picked also gets the token habits. The text is
  in `AgentGuide` (`daemon/aviaryd/Runs/AgentGuide.swift`).
- The note opens the managed memory file; the import line of a memory link (C72) follows it.
  When the note does not fit in the guest's 8 KiB of system files it is left out without a
  note; a notebook that does not fit no longer takes the note with it.
- With Auto, the run's environment gets `CLAUDE_CODE_SUBAGENT_MODEL` one step below the pick
  (Fable to Opus, Opus to Sonnet, Sonnet and Haiku to Haiku). A subagent that names its model
  keeps it. The person's own `run.environment` value wins.
- No hook was added: a hook that prints text costs tokens on every event, a memory file is read
  once and then cached.
- Left out: the schema key `auto.subagentModel` of the plan's proposal. The person can set the
  variable in `run.environment` instead.

Not verified in a VM: that Claude Code 2.1.332 reads `/etc/claude-code/CLAUDE.md` and takes the
variable for a subagent with no model.

### C75. Effort follows Auto, and the session panel shows subagents and cost (owner's request, 6 December 2026)

- When the run's model is Auto, its effort is Auto too. The daemon passes no effort flag, so the
  agent keeps its own default for the model Auto chose. The panel shows the effort as "Auto"
  with no step filled and no picker; it cannot be changed there.
- The model's short name stands small beside the effort bar. With Auto the model label reads
  "Auto · <model>" once Auto has chosen.
- A Subagents group lists each call of the agent's `Agent` (or `Task`) tool, live: its type,
  whether it still runs, the session's effort, and its model (the call's own `model`, else the
  model of the first subagent request after it). Claude Code sends no per-subagent effort, so
  every subagent shows the session's effort.
- The Tokens group keeps the session bar and its legend. The per-turn bars become one bar with
  a colour per turn, and the cost at API list prices (`ModelPrices`, read on 6 December 2026;
  5-minute cache writes). Calls of a model not in the table are left out, and the caption says
  so.

Not verified in a VM: that the `Agent` tool's input reaches the trace with `subagent_type`.

### C76. The panel shows models and sizes as steps, the effort a request used, and Auto sets the size (owner's request, 6 December 2026)

Reason: the owner asked that the model is not a menu but steps by price, like the effort; that
the context size is shown the same way; and that, under Auto, the panel shows the effort the
turn really runs with.

- The model row of the session panel is a step bar of the agent's models, cheapest first, by
  the output price in `ModelPrices`. Claude Code's aliases (fable, opus, sonnet, haiku) price as
  their newest model. Models of the same price share a step; a model without a price is left
  off. The menu stays behind the bar. Under Auto the chosen model's step is filled.
- A Context size row shows the common sizes (100K, 200K, 400K, 1M) inside the agent's range as
  steps; its menu offers Agent default, Aviary decides and the sizes, and saves for the project
  as amendment C70 does. Under the Auto model the row says Auto and is locked, unless a number
  was saved.
- With the Auto model the daemon treats the run as under `auto.context = apply`, so Aviary
  sets the size at start from the last run. A saved number still wins.
- The gateway reads `output_config.effort` of each Anthropic request and writes it on the
  `context` event as `effort`, only when it is one of low, medium, high, xhigh, max. Under Auto
  the effort row fills that step and says "Auto · high". Not verified in a real run that
  Claude Code sends the field.

### C77. The token habits go to every Claude Code run (owner's request, 6 December 2026)

Reason: the owner's goal is work of full quality at the lowest token cost, with or without
Auto. The habits of C74 no longer wait for Auto; every Claude Code run gets the sandbox note
and the habits in its managed memory (about 300 tokens, read once and cached). The habits
say to save tokens only where it costs no quality. The smaller subagent model stays an Auto
feature.

### C78. Auto starts on the middle model and gives design work the strongest (owner's answer, 6 December 2026)

Reason: the owner answered "Sonnet, Fable for design". With no earlier run of the project and
agent, the rules picked the first listed model, the costliest (Fable). Now:

- No earlier run: the Sonnet model of the list, else the middle one (reason `middleDefault`).
- Task text with design or complex words (design, architect, complex, trade-off, redesign,
  "plan the", tarahi, memari, pichide, and the Persian words): the Fable model of the full
  list, even after cheaper runs narrowed the candidates (reason `designTask`).
- The rules read the task text in the daemon for these words, also with `auto.provider =
  rules`. The on-device model is still asked only with `local-model`. The text never leaves
  the daemon and the advisor step holds no task text.
- The session panel names the model in full ("Fable 5.2", "Auto · Sonnet 5.5"); Model and
  Effort stand together under the context meter; the Effort row shows only the effort.

### C79. A placeholder in the body may go to its own host (owner's go-ahead, 6 December 2026)

Changes spec 7.8, which refused a placeholder in a request body everywhere.

Reason: in a real run the agent's conversation came to hold the text `avx_ph_` (it had
searched a source tree that holds that text). Every model request then carried it in its
body and was refused, and the agent retried without end. The run could not go on.

- A request that carries its placeholder in the credential header of its rule, over https,
  to the host of that credential, may hold a placeholder in its body. The body passes
  unchanged. It is never rewritten: a placeholder in a body is never swapped for the secret.
- This is not a leak: that host already gets the real secret in the header, and the body
  holds only the placeholder.
- Everything else stays refused with the alert `placeholder-misuse`: a placeholder in the
  target, in any other header, in a body sent to another host, over http, to a host with no
  credential, without a valid credential header, and in WebSocket frames.
- The run page says when a run is stuck: when the newest four blocked requests to one host
  have the same reason and no good request to that host came after them, a line names the
  host and the reason and says to stop the run and start a new one.

Open: the owner put the independent security review of this change off. It is listed in
`docs/plans/owner-requests-2026-12-06.md`, section 8, and must be done before a release
that is not a preview.

### C80. The clipboard gate waits three seconds and counts a drag that leaves the view (owner's run, 7 December 2026)

Changes ruling L9 of wave 12 (plan `docs/plans/m5-wave12-plan.md`), which opened the gate for
1 second after a release in the view.

Reason: in the owner's run Claude Code said "sent N chars via OSC 52" after each selection, but
the Mac's clipboard did not change. The run's recording shows plain OSC 52 sets ended by BEL,
which the guard reads correctly. Many came 0.3 to 2.9 seconds after the last redraw of the
selection, so a one-second window refused them.

- The window is 3 seconds. It still opens only on the person's own release in that view, with
  mouse reporting on and neither Option nor Command held, and still allows one write per click
  while the clipboard is unchanged.
- A left button that went down in the view opens the gate on its release even when the release
  is outside the view (a selection dragged past the edge).
- Each refusal is logged with its reason (subsystem `com.iraven.aviary`, category `clipboard`),
  never with the text.

### C81. Auto lets the agent choose each subagent's model; a resume can step up; every choice is logged (owner, 8 December 2026)

Changes the subagent part of C74 and the resume rule of C69.

Reason: the owner saw both subagents of a run on Haiku while the work needed design and review.
He asked for the model to choose by the work it does or gives to a subagent, for the model,
the effort and the context size. He also asked for the two faults found to be fixed: a resume
never reconsidered the model, and the Auto choices were not in the system log.

- Aviary no longer sets `CLAUDE_CODE_SUBAGENT_MODEL`. That variable overrides the model the
  agent names on each Agent call, so it forced one model on every subagent.
- The agent guide tells Claude Code to choose the model and effort of each subagent by its
  task: Haiku for search, logs and tests; Sonnet for code; Opus for architecture, design and
  review; Fable, when listed, only for a narrow question Opus could not settle. It tells the
  agent to say so when its own model does not fit; the person changes the main model, effort
  and context size in the session panel.
- A resume still keeps the model of the run it resumes, unless its new task asks for design
  or complex work (the design words of C78). Then it takes the strongest model.
- Each run start under Auto writes one `notice` line, category `auto`: the model, the reason,
  the effort and the context size. No task text.

Not changed: the main agent cannot switch its own model during a run. Claude Code chooses a
subagent's context size; Aviary cannot set it.


### C82. Aviary shows the agent's model, effort and context; it no longer manages them (owner's request, 11 December 2026)

Retires the `apply` level of C50, and C69, C70, C74 (its habits and subagent model), C75 to C78
and C81. Plan: `docs/plans/next-version-plan.md`, stage A.

Reason: the owner asked Aviary to show what the agent does and to stop deciding for it.

- Removed: model Auto (rules, the local ranker), the effort control, the context size, the warn
  and act marks and the pause at the act mark, the advisor and its ledger, the Compact now and
  Clear buttons, and the XPC calls `reportAdviceStep`, `adviceRecords`, `typeContextCommand`,
  `rankAdvice`, `undoAdvice` and `setAgentModel` (protocol 38).
- `run.agent.model` and `run.agent.effort` stay as plain start options, in the configuration
  file and as CLI flags. Empty means the agent's own default. The value `auto` is no longer
  known: the CLI refuses it, and a start that still carries it runs with the agent's default
  and says "Auto is no longer available; the agent uses its own default model."
- The eight retired keys (`run.context.size`, `run.context.warnAt`, `run.context.actAt`,
  `run.context.atAct`, `auto.context`, `auto.memory`, `auto.model`, `auto.provider`) are skipped
  where a configuration is read, with one notice each: "<key> is no longer used and was ignored."
  A run never fails on one.
- Kept: the context chart, the meter, the token bar with cost, the model and effort a turn
  really used (read from the traffic), the context files, the MCP list, the memory pages, the
  subagents list and the permission mode control. The session panel shows a read-only
  "Environment" block: machine, folder, file mode, branch, network mode, model and effort.
- The `advisor` event is retired; the trace of an old run still shows it.
- The timeline opens in the Duration view (stage T).

### C83. Every agent gets a guide, filled in per run (11 December 2026)

Replaces the guide parts of C74. Plan: `docs/plans/next-version-plan.md`, stage B. Spike:
`docs/spikes/sb1-codex-guide-file.md`.

Reason: the agent should know where it runs, what the network allows and how to ask, whatever
agent it is.

- An agent definition names where its guide goes with the optional key `guidePath`: an absolute
  path (a root-owned file, mode 0644) or a path under `~/` (a home file, mode 0444). At most 255
  bytes, no `..`. An agent without `guidePath` gets no guide.
- Claude Code: `/etc/claude-code/CLAUDE.md`, as before. Codex: `~/.codex/AGENTS.md`; the notebook
  copy of C72 follows the guide in the same file.
- The text is built per run from the run's facts: the VM is the agent's own, the project path
  and whether it is a copy, further folders (read-only), forwarded ports, the network mode, no
  way around a block, how to ask, Git over HTTPS, and that keys are placeholders. At most 60
  lines. It never says the folder is shared with the Mac.

### C84. The agent asks for access, the person answers (11 December 2026)

Plan: `docs/plans/next-version-plan.md`, stage C. Review: `docs/reviews/stage-c-access-review.md`.

Reason: a run in allow-list mode stopped at each new host, and the agent could not ask for one.
The person should answer the request in the app or in the terminal.

- A request has a kind: `host`, `port` or `folder`.
- A request is raised in one of two ways. The gateway raises it when it refuses a name or a
  request with no matching rule. The agent raises it by running `aviary-request` in the VM. The
  command waits for the answer.
- The dialog offers four answers: Deny; Allow once (10 minutes); Allow for this session; Always
  for this project. The dialog shows the agent's reason under the words "The agent says:".
- Rules of stage C:
  - R-C1: a gateway request uses the name the gateway saw. An agent request must pass the check of
    a host rule, or it is refused without a dialog.
  - R-C2: the reason is cut to 500 bytes. It never changes what is allowed.
  - R-C3: no dialog for a host on the deny list, a blocked country or address, the name
    `mac.aviary.internal`, a forbidden or credential folder, or any request in mode `blocked`.
    These are answered `denied` at once.
  - R-C4: one open request per run and target, at most 20 open per run and at most 30 raised per
    run each minute. A denied target is not asked again in that run.
  - R-C5: an open request ends as denied after 120 seconds, or when the run stops.
  - R-C6: an answer adds a rule for exactly the target: that host, port 443 or the port seen, and
    `https` (or `http` only when the request was plain). It never adds a wildcard.
  - R-C7: each raise, answer, expiry and drop writes a trace event and a log line of category
    `access`. The event is a `system` event with note `access-request`, not a new event kind.
    This changes the event kind named in R-C7 of the plan.
- "Always for this project" adds the rule through the same path as the Network page. Folder answers
  add nothing yet.
- The agent is told `allowed` only after the rule is in place.
- New calls: `accessRequests` and `answerAccessRequest` (XPC protocol 39). Guest protocol 9 adds the
  frames `accessRequest` and `accessAnswer`.
- New CLI commands: `aviary access list` and `aviary access answer`.

### C85. A block list beside the allow list (11 December 2026)

Plan: `docs/plans/next-version-plan.md`, stage D.

Reason: a person in open mode needs to block some hosts without an allow list.

- The two modes are named "Allow list" and "Open, with a block list" in the app. The configuration
  gets no new mode value.
- The block list editor on the Network tab edits `run.network.deny`. A change applies from the
  next run. The message "Applies from the next run" stays on the editor.
- New CLI commands: `aviary network block <run> <host>` and `aviary network unblock <run> <host>`.
- In open mode the DNS gate still gives a blocked name an address, and av-proxy refuses the request
  (ruling G3).
- Blocked countries are enforced by the gateway firewall.

### C86. Root on request (11 December 2026)

Spec 8.3 said the agent user has no sudo. Now `sudo <command>` in the run asks the person, in
the same dialog as access requests, showing the exact command. Allow once lets that one command
line run as root once (the rule is removed when it starts, and after 60 s at most); Allow for
this session gives full root until the run ends; Deny is remembered for the run. Return picks
nothing in this dialog. A command that runs a file the agent can change is marked as giving
full root. The network stays controlled on the Mac. Guest protocol 9. Reason: the owner and
the agent could not install software in the VM (stage R; reviews in
`docs/reviews/stage-r-root-review.md`).

### C87. Resume with undecided Changes (11 December 2026)

Changes C30: a run whose Changes are pending or partial can be resumed. The new run starts
from the old run's files; applied rows go into the new base and discarded ones are taken back.
The old set becomes carried (migration 11): it is never applied, discarded or undone, and the
Review list says Carried. A failed or deleted new run gives it back; deleting a middle run of a
chain hands it on. A run cannot be deleted while a resume is built from it. H36 still holds.
Reason: the owner wants to go on where a run stopped (review in
`docs/reviews/resume-carry-review.md`).

### C88. ChatGPT sign-in: two read-only endpoints (12 December 2026, stage F, run F5)

Codex with the Mac's ChatGPT sign-in reads two endpoints before its first model call; without
them the run retries and never ends ("workspace routing discovery failed"). The `openai-chatgpt`
set gains two rules with the same credential slot: `openai-chatgpt-models` (`GET
/backend-api/codex/models`) and `openai-chatgpt-accounts` (`GET /backend-api/wham/accounts/check`,
account and workspace metadata, no chats). Both: GET only, host `chatgpt.com`, port 443, query
ignored, no body, no schema (so neither is checked nor decoded as a Responses request), no
WebSocket. A rule that names the slot must equal one of the three endpoints exactly (the two
above and the Responses call); anything else is refused at plan time and live, in both modes.
Every other path of `chatgpt.com` (the other `wham` paths such as `settings/user`, the `ps`
paths) and `auth.openai.com` stay blocked and never get the token. This widens review S1 (one
endpoint) to three. Read by the managing session; the independent review is still open.

Two more findings of run F5, part of C88. (1) Codex compresses its request body, which the gateway
cannot check; the ChatGPT way starts Codex with `features.enable_request_compression=false`
(`launchArgs` of the choice in `codex.json`). (2) The model check accepted a placeholder of
letters, digits, `_` and `-` only; the ChatGPT placeholder is shaped like a JWT
(`<minted>.<payload>.<signature>`), so after the run's `avx_ph_` prefix a `.` is now allowed too.
The prefix, the 128 byte limit and the injector's exact match are unchanged.

(3) Codex in ChatGPT mode sends its tool definitions as an input item of type `additional_tools`.
The ChatGPT schema (only) allows that item type, and the tools inside it go through the same check
as the top-level `tools`: server-side and unknown tool types are refused. The shape is inferred,
not captured from a real body.

(4) Codex groups deferred tools as a tool of type `namespace` with its own `tools` list. The ChatGPT
schema (only) allows it, one level deep: each inner tool gets the same check as a top-level tool, a
namespace inside a namespace and a namespace without a `tools` array are refused. Shape inferred.

(5) Codex also sends an input item of type `configuration_update` (instruction text). The ChatGPT
schema (only) allows it as an ordinary item with the generic checks. Shape inferred.

(6) Codex sends a top-level `client_metadata` object. The ChatGPT schema (only) allows it, typed as
an object like `metadata`.

(7) Codex sends the top-level fields `access_programs`, `request_country`, `stream_options` and
`prompt_cache_options` as well (field list read from the Codex binary). The ChatGPT schema (only)
allows them with tolerant types. Their values are read past, not checked, like `metadata`; the
parser's size, depth and duplicate-key limits still apply. The shapes are inferred.

(8) Review of 14 December 2026 (`docs/reviews/k2-c88-review.md`, four passes). The new ChatGPT
items are checked inside: content parts on every item, `tools` only on `additional_tools`;
`additional_tools` holds only type, id, role and tools; `configuration_update` holds flat values
only and refuses request-level names; `client_metadata`, `access_programs`, `stream_options` and
`prompt_cache_options` are checked as small trees (depth 3, size caps). Banned names (tools, file
references, server-side tools) are matched without case, `-`, `_` or `.`, at any depth. Shapes
were fitted to real Codex runs (run F5 passed again on 14 December 2026). Open should-fix:
`access_programs` is a deny list, not an allow list.

## C89. Containers in the run (group K, 14 December 2026)

The base image holds rootless Podman, `podman-docker` and Compose v2 (spike SK-1). The guest
starts the agent user's systemd manager and Podman socket before the agent and gives the agent
`DOCKER_HOST`. Docker Hub pulls go to the mirror `registry.aviary.internal`, which the gateway
forwards to `av-registry`, a pull-through cache on a Mac loopback port (spike SK-2), only when the
run's policy allows every Docker Hub host; otherwise Podman pulls direct and the normal policy
judges it. The cache verifies every digest, keeps a 10 GiB free-disk floor and a size limit
(`images.containerCacheLimitGiB`, default 20). Guest protocol 10 adds container list, log and
action frames; XPC protocol 43 adds the container and cache image calls. Reviews:
`docs/reviews/k2-c88-review.md`, `docs/reviews/k4-containers-review.md`.


## C90. Direct mount is built, with read-only protected paths (group W, 15 December 2026)

Spec 9.12 and 9.13 are built as written: `--fs direct` and the New Run choice share the project
folder itself with the run's VM (the `workspace` entry of a multiple-directory share), with no
copy, Review, Apply or Undo; one Direct run per project; the 3.11 confirmation once per project
in the app and a one-line notice in the CLI; the secret list before start; the start snapshot
(clonefile, at most 5 GB) and the run-end list with "Can run on your Mac" flags.

Added by the owner's request: the files that run by themselves (`.git/hooks`, `.git/config`,
`.gitmodules`, `.gitattributes`, `.claude`, `.codex`, `.cursor`, `.factory`, `.mcp.json`,
`.vscode`, `.idea`, `.zed`, `.husky`, `.pre-commit-config.yaml`, `lefthook.yml`,
`.lefthook.yml`, `.envrc`) are bound read-only by root in the guest, with their parent folders
pinned. The agent asks for one with the new access kind `path` (answers Deny, This session,
This project; `.git/hooks`, `.git/config` and `.claude` can never be stored for a project).
Guest protocol 11 and XPC protocol 44.

Limit, chosen by the owner (way B of `docs/reviews/w-direct-review.md`): the binds stop
mistakes, not an agent that works against them. APFS ignores case, so another spelling of a
protected name reaches the same file; a protected name missing at start can be created. The
run-end list flags both. The confirmation says so. A guard layer in the guest (FUSE) is left
for a later version. The live FSEvents record of 9.12 is not built.

## C91. The access request panel (group W, 15 December 2026)

When an access request opens, the app shows a panel under the menu bar icon without taking the
keyboard from the terminal, with the run, the agent, the project path, the kind, the target,
the agent's reason and the answer buttons; a notification carries the same text. When no app
has read the requests for 5 seconds, the daemon opens the app in the background (at most once
in 30 seconds). Reason: runs started in a terminal must never wait for an answer nobody sees.

## C92. Claude Desktop sessions in a run over SSH (group D, 18 December 2026)

Claude Desktop's Code tab can run its sessions inside an Aviary VM. Reason: the owner wants the
Claude desktop app's work to run isolated, on his own folders, without a macOS VM (group M).
- Transport: `aviary ssh-proxy` (an SSH `ProxyCommand`) joins the connection over XPC and vsock
  port 1017 to `sshd -i`, started by `aviary-guest` per connection (guest protocol 12, XPC 45).
  No TCP port is opened on the Mac or in the VM. The base image keeps `openssh-server` with its
  service masked and no host keys; the gate's config and the authorized key are root-owned,
  key login only, every forwarding off; the key is one per user in the data folder.
- The Desktop run: one per user, started by the first connection, ended 30 minutes after the
  last one; it shares the visible top-level folders of the home (not dot folders, `Library`,
  `bin`, `Applications` or home toolchains; editable in Settings), each with Direct mount at
  its Mac path. Protected paths of C90 apply to every repository found under them (a scan at
  start and every 30 s). Plugin OAuth tokens Desktop writes in the VM are emptied.
- No undo for the Desktop run: an FSEvents record on the Mac gives the run-end list (protected
  names, files that can run on the Mac, dot files). The confirm sheet says so, with C90's
  sentence on trust.
- `~/.ssh/config` changes only when the person turns it on (`aviary desktop enable` or
  Settings): one marked `Include` line at the top; uninstall removes it.
- Known limits: a protect pass cut short by its folder budget is logged in the guest, not shown
  in the app; Desktop's own processes run as the same user as anything else in the VM; the Chat
  tab of Claude Desktop runs at Anthropic, not here.

## C93. The licence is Apache-2.0 (owner, 19 December 2026)

The owner asked in words for the licence of all iRaven products to change to Apache-2.0, on
GitHub and on the site. For Aviary:

- `LICENSE` holds the standard Apache License 2.0 text. A `NOTICE` file names the product and
  the holder as "the Aviary authors", until the owner names the legal holder.
- Releases up to 0.3.0 were published under FSL-1.1-Apache-2.0 and keep it. From 0.4.0 on,
  every version is Apache-2.0.
- The public copy on GitHub (`iRavenIO/aviary`) takes the change from GitLab.
- The site and Muninn and Huginn belong to the iRaven repository and its session; Preen's own
  session changes Preen.

Reason: the owner's decision. It replaces the licence set on 6 December 2026.
