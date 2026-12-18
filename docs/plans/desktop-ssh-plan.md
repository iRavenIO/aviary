# Group D: Claude Desktop sessions in a run over SSH

Status: planned, not built. Owner's approval: 15 December 2026 ("Ok khobe man movafegham ssh
khobe"), recorded in `.claude/rules/project.md`. Research: `docs/research/claude-desktop-ssh.md`.
Short entry in the task order: `docs/plans/remaining-tasks.md`, sections 1 and 7c.

## 1. Goal

The person uses the Claude desktop app on the Mac as the window, while the work happens in an
Aviary run:

- Claude Code runs in the run's Linux VM, not on the Mac.
- Every tool call (Bash, reading and writing files, git, package installs) runs in the VM.
- Every network request of Claude Code and of its tools goes through the run's gateway, with the
  same allowlist, trace and access request panel as any other run.
- The person's real Claude credential never enters the VM (target; spike SD-1 decides if it can
  be met).

This replaces group M (a macOS VM) for the Claude desktop app. Group M stays in the plan for
other Mac-only apps.

## 2. What is out of scope

- Desktop's own browser tools (Claude in Chrome, the built-in browser) run on the Mac. They stay
  outside the run. Stage G (the agent browser in the VM) is the answer for browsing.
- Desktop's connectors (Gmail, Calendar and others) run on Anthropic's side, not in the VM.
- Windows and Linux hosts. Aviary runs on macOS only.

## 3. How Desktop connects (official docs, December 2026)

- On macOS, Desktop runs the Mac's OpenSSH client and reads `~/.ssh/config`, including
  `ProxyCommand` (Desktop 1.37937.0 or later). A RemoteCommand is not run.
- First connection: it installs Claude Code and a helper under `~/.claude/remote/` on the remote
  machine (about 1 GB, not on a noexec mount). It needs a working shell and SFTP.
- It signs Claude Code in on the remote machine as the person, for up to 30 days, unless the
  organisation runs Desktop on a third-party provider.
- It turns off agent, port and X11 forwarding on its own connection.
- It logs in at least twice per connection. Raise `ConnectTimeout` past 90 s for a
  `ProxyCommand` that can wait.

Sources: <https://code.claude.com/docs/en/desktop-ssh>,
<https://code.claude.com/docs/en/desktop-ssh-troubleshooting>,
<https://code.claude.com/docs/en/desktop-ssh-admin>.

## 4. Design

```text
Claude Desktop (Mac)
  -> /usr/bin/ssh, Host aviary-<run> from ~/.ssh/config
     -> ProxyCommand: aviary ssh-proxy <run>
        -> aviaryd (XPC) -> vsock port PortSSH of the run's VM
           -> aviary-guest -> sshd -i as user agent (key login, sftp-server)
              -> ~/.claude/remote/ claude  (all tool calls in the VM)
                 -> network: the run's gateway (allowlist, trace, credential slots)
```

### 4.1 Facts this design keeps

- The VM keeps exactly one network device, a file handle to the gateway
  (`daemon/aviaryd/VM/LinuxConfig.swift:324`, checked by
  `daemon/aviaryd/VM/ConfigInspection.swift:400`). No TCP port on the Mac, no NAT, no vmnet.
- The host reaches the guest only over vsock. `aviary-guest` listens on ports below 1024
  (amendment A1; `guest/linux/internal/proto/limits.go`). Group D adds one port.
- `sshd` is not a service in the VM. It starts once per connection as `sshd -i` from
  `aviary-guest`, so nothing listens inside the VM either.

### 4.2 Keys

- One key pair per run, made by the daemon at the first `ssh-proxy` call, under the run's folder
  in the data root (mode 0600). Never the person's own SSH key (group S handles that key).
- The public half goes to `/home/agent/.ssh/authorized_keys` through the control channel. It
  is protected from the agent like the other protected paths.
- The host key of the VM is made at run start; `ssh-config` prints it as a
  `KnownHostsCommand` or a per-run `UserKnownHostsFile`, so the first connection does not ask.

### 4.3 The credential (decided by SD-1)

Aviary's own Claude runs keep the real token on the Mac. The VM holds a placeholder and the
gateway puts the real token in on the way out (`gateway/internal/inject/slots.go`). Group D
wants the same for Desktop's remote Claude Code. Three outcomes are possible:

1. Desktop finds Claude Code in the VM already signed in (with the placeholder) and does not
   write its own sign-in. Then the design above is complete.
2. Desktop always writes its own sign-in. Then the gateway cannot hide it: the agent can read a
   30-day token. Stop and ask the owner: option A (accept for this mode, with a warning in the
   app and the CLI, and delete `~/.claude/remote/` and the sign-in at run end; needs an
   amendment) or option C (drop group D, keep group M).
3. Desktop's third-party provider setup can point at Aviary's gateway and so skip the remote
   sign-in. Then group D adds a small provider endpoint to the gateway. Needs its own task.

## 5. Tasks

Order: SD-1 first; D1 to D6 only after SD-1 has a result and, for outcome 2, the owner's answer.
Builders follow `docs/plans/builder-rules.md`. Each task names its files; one owner per file.

### SD-1 (spike, manager, needs the owner at Desktop)

- Build a throw-away prototype on a spike branch of the working tree, not committed to `main`:
  `openssh-server` installed by hand in a run (stage R root request), a minimal vsock relay for
  `ssh-proxy`.
- The owner opens Desktop, adds the host, connects once.
- Record in this file, section 7:
  - the hosts the remote install and sign-in reach (from the run's trace);
  - which of the three outcomes of 4.3 happens, and where the sign-in is written;
  - whether SFTP and the second login work over the relay;
  - Desktop's version.
- Remove the prototype after the spike.

### D1: guest side (builder-boundary)

- `guest/linux/internal/proto/limits.go`: `PortSSH`, the next free port.
- `guest/linux/cmd/aviary-guest/main.go` and a new `guest/linux/internal/sshgate/`: accept on
  `PortSSH`, start `/usr/sbin/sshd -i -f /etc/aviary/sshd_config` per connection, join the
  streams, at most 4 open connections, close on run stop.
- `/etc/aviary/sshd_config` (written by the guest at configure time): `AllowUsers agent`,
  `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `PermitRootLogin no`,
  `AllowAgentForwarding no`, `AllowTcpForwarding no`, `X11Forwarding no`,
  `PermitTunnel no`, `Subsystem sftp internal-sftp`.
- Guest protocol: raise by one; a host that is older refuses `ssh-proxy` with a clear line.
- Tests: Go unit tests for the config text and the connection limit; a refused password login.

### D2: image (builder)

- `imagebuilder/templates/base-user-data.tmpl:281`: keep `openssh-server` (remove it from the
  purge line), mask `ssh.service` and `ssh.socket`, delete the image's host keys (made per run).
- The `build-base` acceptance changes from "openssh-server absent" to "installed, masked, no host
  keys". Needs an amendment (D6).
- Note: a new base image. State the build cost before running it.

### D3: daemon and CLI (builder-boundary)

- `daemon/aviaryd/Telemetry/GuestChannels.swift`: open a stream to `PortSSH` on request.
- An XPC call `openSSH(run)` that hands the CLI a file handle; only for a run that is running
  and owned by the calling user.
- The per-run key pair and host key of 4.2.
- `cli/aviary/Run/SSHProxyCommand.swift`: `aviary ssh-proxy <run>`, joins stdin and stdout to
  the handle, exits when either side closes.
- `cli/aviary/Run/SSHConfigCommand.swift`: `aviary ssh-config <run>` prints:

  ```text
  Host aviary-<run>
    User agent
    IdentityFile <data root>/runs/<run>/ssh/id_ed25519
    UserKnownHostsFile <data root>/runs/<run>/ssh/known_hosts
    ProxyCommand /usr/local/bin/aviary ssh-proxy <run>
    ConnectTimeout 120
  ```

- `docs/cli-reference.md`: both commands.
- Tests: the XPC call refuses a stopped run and a run id that does not exist; the CLI output.

### D4: gateway and credential (builder-boundary; shape set by SD-1)

- Allowlist entries for the hosts SD-1 found, only for a run started with Desktop access on.
- Outcome 1: the placeholder sign-in file in the VM, as for Aviary's own Claude runs.
- Outcome 2 with option A: at run end delete `/home/agent/.claude/remote/` and the sign-in
  file; a warning line in the app and in `ssh-config`.
- Outcome 3: the provider endpoint.

### D5: the app (builder)

- The run's page: a line "Open in Claude Desktop" with the host name `aviary-<run>` and a Copy
  button for the `ssh-config` entry, plus one sentence on what runs where.
- A render test.

### D6: scenario, docs, records (manager and builder)

- Scenario `d-desktop-ssh` in `tests/integration/runner/` (next to `RunDirectScenario.swift`):
  - `ssh -F <generated config> aviary-<run> true` exits 0;
  - an SFTP put and get;
  - `lsof -iTCP -sTCP:LISTEN` shows no new port on the Mac;
  - a password login is refused;
  - after run stop, `~/.claude/remote/` is gone (outcome 2) and a new connection fails cleanly.
- Amendment C92 in `docs/v1-amendments.md`: sshd in the image, the new vsock port, the
  credential outcome.
- `docs/owner-test-plan.md`: the Desktop part by hand (add the host, connect, run a tool call,
  see it in the run's trace).
- `docs/HANDOVER.md`: state and resume point.

### D7: Aviary in Desktop's "Runs on" list by default (owner, 18 December 2026)

The owner wants Aviary set up by the install, so a person never edits SSH files: Claude Desktop's
"Runs on" menu (Local, Cloud, Add SSH connection, Other machines) shows Aviary next to Local,
ready to pick, and the person can make it the default.

- The installer (and the app at first start) writes `~/.aviary/ssh/config` with the Aviary
  hosts and adds one line `Include ~/.aviary/ssh/config` at the top of `~/.ssh/config`, marked,
  removed by the uninstaller. It asks once before it changes `~/.ssh/config`.
- One host per project (`aviary-<project>`), so Desktop's folder choice maps to an Aviary
  project; the `ProxyCommand` starts the project's run when none is running (`aviary ssh-proxy
  --project <id>`), and an SSH connection keeps the run awake (see 7, finding F1).
- Desktop keeps its saved SSH connections in its own settings. Whether Aviary can add a saved
  connection there, or only the person can (Add SSH connection, one host name), is checked in
  SD-1. Aviary does not write Desktop's private files unless Desktop documents them.
- The app shows a one-line step: "In Claude Desktop: Runs on > Add SSH connection > aviary-<project>"
  with a Copy button, until Desktop lists it.

## 6. Security review

Independent review before commit, as the project rules require, of D1 (the guest gate and the
sshd config), D3 (the XPC call, the keys) and D4. Points to check:

- No path from the VM to the Mac other than the existing channels plus `PortSSH` as a byte pipe.
- The agent cannot change `authorized_keys` or the sshd config.
- No forwarding of any kind; no port opened on the Mac or in the VM.
- The real Claude credential: where it lives, who can read it, when it is deleted.

## 7. Spike results

- 18 December 2026, scenario `sd1-desktop-ssh` passed: `openssh-server` 1:9.6p1 installed in a
  run by a root request; from the Mac, through `aviary run -p <port>:22`: key login, SFTP put and
  get, password login refused. Mac client OpenSSH 10.5p1.
- F1: a run goes on standby after 60 s with no terminal input or output (`StandbyClock`,
  `idleLimit`); standby closes the forwarded ports, and a forwarded connection is no activity.
  So an idle run refuses Desktop's connection. D3 must wake the run on a connection and count
  SSH traffic as activity.
- Desktop part, 18 December 2026 (owner's Desktop, his account, connection `aviary-sd1` added by
  hand with "Add SSH connection"): it connected through the forward, installed 337 MB under
  `~/.claude/remote/` (`ccd-cli/2.1.352-...`, `srv/`, `run/`, `plugins/`, `session-folders/`),
  wrote `~/.claude.json` (account info, no token) and `~/.claude/.credentials.json` (mode 0600).
  That file held only `mcpOAuth` entries for the person's plugins, every `accessToken` empty.
  No Claude sign-in token was found on disk (a name search and a grep for token markers). The
  session ran a command and wrote `~/test.txt` in the VM.
- So the Claude token seems to stay in the memory of Desktop's remote processes, not on disk
  (closest to outcome 1 of 4.3). Not proven: those processes run as `agent`, the same user as
  anything else in the VM, so a process of that user can read their memory. D4 must decide if a
  second user for Desktop's processes is needed. A connected plugin would write a real
  `accessToken` into the VM: D4 must keep `mcpOAuth` out (or empty).
- Desktop's SSH sessions exist only in the Code tab; the Chat tab runs on Anthropic's side.

## 8. Cost

- SD-1: one manager session with the owner, about one hour, one run VM.
- D1 to D6: about 6 small tasks, one base image build, one scenario run.
- Usage mark for this group: 85% of "Weekly, all models" (rules, 15 December 2026).

## 9. Design v2: the person's own folders (owner, 18 December 2026)

The owner, after SD-1: "build D", and the folder the person selects in Claude Desktop must be
the real Mac folder, mounted into the VM like a volume, so the agent changes it directly, as
with `aviary run` on a folder. The person must not be limited in which folder he picks. This
section replaces sections 4 and 5 where they differ; D7 stays.

### 9.1 Shape

- One **Desktop run** per Mac user, not one per project. Desktop's host is `aviary`. The
  `ProxyCommand` (`aviary ssh-proxy`) starts the Desktop run when none is running, wakes it
  from standby, and joins the connection to the guest's SSH port over vsock.
- The Desktop run shares the person's **folder roots** with Direct mount (spec 9.12, group W),
  each at **the same path as on the Mac** (`/Users/<name>/Sites/...` in the VM too). In
  Desktop's folder picker the person browses those paths and picks any folder under them; the
  agent writes the real files.
- Folder roots, decision of the managing session: every visible top-level folder of the
  person's home (`~/Desktop`, `~/Documents`, `~/Downloads`, `~/Sites` and the others), each a
  Direct root of its own at the same path. Not the home itself (`ShareRoot` refuses it), no dot
  folder (`~/.ssh`, `~/.aviary` and the others), not `~/Library`, not `~/bin`
  (`ShareRoot.sensitiveFolder`). The VM never shows the hidden parts, so no mask is needed. A
  top-level folder made later appears at the next start of the Desktop run. The person can
  narrow the list in the app (Settings, Claude Desktop). Why: the owner wants no limit on the
  folder; this is the widest choice the existing share rules allow.
- Protected paths of W apply to every git repository and agent folder under the roots: the
  guest finds them at start (depth 6) and again every 30 s, and binds them read-only as W does.
  A repository cloned during the run is protected at the next scan; the run-end list of W
  flags anything written in a protected name in between.
- No agent of Aviary runs in the Desktop run: Desktop's Claude Code is the agent. The run's
  agent is `desktop`: it starts nothing and the run lives while it has SSH connections or for
  30 minutes after the last one.
- An SSH connection counts as activity and keeps the run out of standby (finding F1).
- Network: the run's gateway, allowlist mode with the Anthropic hosts and Desktop's install
  hosts; every other host raises the access request panel, as in any run. Desktop holds its
  own Claude sign-in; Aviary adds no credential.
- Sign-in token: not on disk (SD-1). Desktop's remote processes and the shell run as `agent`.
  A second user is not added in this version; recorded as a known limit (an agent process can
  read the memory of Desktop's own process, which is the same agent).
- `mcpOAuth`: the guest empties every `accessToken` in `~/.claude/.credentials.json` that
  Desktop writes, and the app's warning text says plugins that need sign-in do not work in
  Aviary. (A plugin's token must not land in the VM.)

### 9.2 Tasks (each a small Sonnet task; Opus reviews the feature once at the end)

- D1 guest: `PortSSH` (vsock, next free below 1024), `sshd -i` per connection as `agent`,
  the sshd config of section 5 D1; guest protocol +1.
- D2 image: `openssh-server` kept, service masked, no host keys in the image; host keys made
  per run; build-base acceptance updated.
- D3 daemon: XPC `openSSH`, the per-user Desktop run (start on demand, wake, keep awake while
  connected, end 30 min after the last connection), the per-user key pair.
- D4 CLI: `aviary ssh-proxy` (stdin/stdout to the XPC handle) and `aviary ssh-config`.
- D5 share: the Desktop run's roots (visible top-level home folders) with Direct mount at the
  same Mac paths; sensitive roots refused (ShareRoot).
- D6 guest protect: the scan for git repositories and agent folders under the roots, at start
  and every 30 s; the `mcpOAuth` emptying.
- D7 install: `~/.aviary/ssh/config`, the marked `Include` line in `~/.ssh/config` (asked once),
  removal in the uninstaller and `scripts/clean-reinstall.sh`.
- D8 app: Settings, Claude Desktop: on or off, the roots, the step "Runs on > Add SSH
  connection > aviary" with Copy, the state of the Desktop run; the run list shows it.
- D9 scenario `d-desktop-ssh` (ssh via the proxy, a file written in a Mac folder under a root
  is on the Mac, a dot folder of the home is not visible, a protected path is read-only, an idle run wakes
  on connect), amendment C92, owner test plan, handover.

### 9.3 Ruling on review finding 1 (managing session, 18 December 2026)

The review's blocker 1: a run with several direct roots has no start snapshot and no run-end
list, the two safeguards amendment C90 relied on. A content snapshot of whole home folders is not
practical (size, time). Ruling:
- Run-end list: the daemon records, for the life of the run, every path changed under each root
  with an FSEvents stream on the Mac (the "live record" W left open), and builds the run-end list
  from it: protected names (W's list, compared without case), files that can run on the Mac
  (executable bit, `.command`, `.app`, scripts in hooks folders), dot files, and a count of the
  rest. Shown as for a Direct run.
- No undo for the Desktop run: there is no snapshot, so the run-end list is a report, not a
  restore. The confirm sheet (D8) says this in plain words, with the C90 sentence ("This stops
  mistakes, not an agent that tries to get around it: use it only with an agent you trust.").
- The single-root Direct run of W keeps its snapshot and undo unchanged.

### 9.4 Read-only roots, the chosen folder writable on Allow (owner, 18 December 2026)

The owner: when he picks a folder in Claude Desktop, that folder must be the one given to the
agent; the other folders must not be changed. He agreed to: every root read-only by default,
and the folder where a Claude Desktop session works becomes writable after he allows it in the
access request panel ("Ok hamino anjam bede ... porsidan ro ham bepors ... ye allow mizane").
- Guest: every direct root of the Desktop run is mounted read-only. A watcher (every second)
  finds processes of user `agent` whose executable is under `/home/agent/.claude/remote/`
  (Desktop's Claude Code) and reads their working folder. A working folder under a root that is
  not writable yet raises one access request of kind `path` (target: that folder; reason:
  "Claude Desktop wants to change files in <folder>"), once per folder per run.
- Answers: Deny (stays read-only, asked again only in a new run), This session (writable until
  the run ends), Always (writable now and in later Desktop runs; stored in `desktop.json` as
  `writable`, sent in `configureRun` so it is writable from the start). On allow the guest binds
  that folder read-write over the read-only view and applies the protected paths inside it
  again (they stay read-only).
- Unmount is not used: a folder a process is in cannot be unmounted cleanly; read-only never
  breaks a running process.
- Tasks: G1 guest (read-only roots, watcher, request, grant mount, protect again; proto field
  `writable` in `directRoots`), G2 host (answers, `desktop.json` `writable`, the panel text,
  Settings list of always-writable folders with Remove), G3 scenario (read-only by default, the
  request appears for a fake Desktop process, Allow makes it writable, a sibling stays
  read-only, protected paths stay read-only, Always survives a new run).
