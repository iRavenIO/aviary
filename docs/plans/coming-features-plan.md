# Coming features: plan for four later features

Status: **Coming soon, not started.** The owner decided this on 6 December 2026. Nothing here is built now. This plan is detailed enough that a later session can build it without the owner, apart from the decisions and real-machine steps listed below.

Build order:

1. **Always-on runs (feature 3).** It is the smallest and keeps the whole security promise. It also builds the long-lived run and restart path that the live folder and containers then use.
2. **Live folder (feature 1).** The owner wants it most. It brings back Direct mount from ADR 0006, so it needs his decisions first.
3. **Containers in the VM (feature 2).** It changes the base image and needs a spike on a real VM. Long-lived services gain from always-on runs.
4. **Docker Sandboxes engine (feature 4).** It depends on a closed product and needs a Docker account and a spike. The research (`docs/research/sbx-engine.md`) recommends it last.

What the owner must decide or do:

1. Accept the live folder's loss of review and undo, and its notice text (research question 3).
2. Choose how a live-folder run handles files given to a run (C34) and further folders (C38). Either they are off, which keeps one share as FS-3 says, or they get a second share, which changes MC-2.
3. Choose what happens with hard links in a live folder: start is refused, or the person confirms a list.
4. Choose whether containers are on per project (recommended) or on for every run (research question 4).
5. Choose what an always-on run does before login, when the keychain is locked: wait for login, or run without credentials until login.
6. After the feature 3 spike, run the one `sudo` command on his own Mac and restart it, with FileVault off and with FileVault on.
7. For feature 4: say whether a Docker account and Docker telemetry are acceptable (research question 1). If yes, run the spike commands after `sbx login`.
8. Say whether he wants "Coming soon" choices shown in the app now (see the last section). Nothing is shown unless he asks.

## 0. Rules for every task

- Each task covers one package and about five files. Its brief names the files, functions and line ranges (`.claude/rules/project.md`, "Cost, time and code quality"; `docs/plans/builder-rules.md`).
- Builders never edit `docs/`. The managing session writes the amendments, the ADR text, the traceability rows and the test plan sections.
- **builder-boundary** is used for `gateway/`, `daemon/aviaryd/Gateway/`, `daemon/aviaryd/VM/`, the guest protocol and vsock, the apply engine (`daemon/aviaryd/Changes/`), credentials, and any code that decides what the VM can reach. Every builder-boundary task carries negative tests.
- Current numbers: XPC protocol 28, guest protocol 7, storage schema 8, next amendment C62. The numbers below assume the order 3, 1, 2, 4. If the order changes, take the next free number at build time.
- Every new XPC field is optional. A reply without it must still decode, as C60 and C61 do.
- Every feature ends with an independent review of its sensitive files, one full gate, render images where the app changed, and a section in `docs/owner-test-plan.md`.

| Feature | Amendment | Other records | XPC | Guest | Storage |
|---|---|---|---|---|---|
| 3 Always-on runs | C62 | ADR 0007 amendment (TODO-2 decided for this kind of run) | 29 | none | 9 |
| 1 Live folder | C63 | ADR 0006 amendment (Filesystem row); ADR 0007 amendment (TODO-1) | 30 | 8 | none expected |
| 2 Containers in the VM | C64 | none | 31 | 9 | none |
| 4 sbx engine | C65 | ADR 0009 (a second engine) | 32 | none | 10 |

## 1. Feature 3: always-on runs

### 1.1 Goal

A person can mark a run as "Keep running", and it then stays up until they stop it. After a Mac restart the run comes back at login, or before login if the person has installed the system service. A restart rule decides when it comes back.

### 1.2 Security promise

What it keeps: everything. The run still has its own VM, the same gateway, a per-run CA, placeholders in the guest, and review for a copied workspace.

What changes:

- The VM and its disk now live past a restart of the Mac.
- With the system service installed, Aviary's daemon runs from boot, as the person's user, before anyone logs in.
- The macOS keychain is locked before login (`KeychainSecretStore` uses `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), so no credential can be read until login.
- With FileVault on, macOS starts nothing before the first login after a restart. In that case "before login" never happens.

Notice text, shown in the app when Keep running is turned on and printed by the CLI for `--keep-running`:

> This run stays up until you stop it. It comes back after the Mac restarts, once you log in. To bring it back before login, install the system service in Settings. Before login it has no access to your keys, and with FileVault on nothing starts before you log in. A run that keeps running does not go to standby, so it keeps using memory.

### 1.3 Rulings this plan proposes (amendment C62)

- **New keys.**
  - `run.keepRunning` (true or false, levels P and R).
  - `run.restart`, with three values:
    - `after-restart` (the default) brings the run back after a restart of the Mac or the daemon;
    - `always` also brings it back after the agent exits or the VM crashes;
    - `never`.
  - Both keys join the list of keys that `setProjectSetting` accepts (C37).
- **How a run comes back.** It comes back as a continuation in its chain (C30, C60), not by moving an ended run back to Running. The state machine in `shared/AviaryKit/Sources/AviaryKit/Models/Run.swift` stays as it is.
  - The old run is marked Interrupted with the reason "continued in run <id>". It makes no change set.
  - The new run takes over the old run's VM disk clone and its workspace, and starts the agent with `launch.continueArgs`.
  - This decides TODO-2 of ADR 0007 for keep-running runs only. Every other run keeps the ADR 0007 behaviour.
- **Restart limit.** At most 5 restarts in 10 minutes. After that the run stays Interrupted with the reason "restarted too often".
- **Stop and delete.** Stop by the person always ends the chain. A deleted run never comes back.
- **Disk space.** A restart is a start, so ADR 0007 applies unchanged: no start below 5 GB free. The run shows "Waiting for disk space" and is tried again when free space rises. The thresholds do not change.
- **Standby.** A keep-running run never goes to standby. This changes C31 for keep-running runs, because C41 closes port listeners at standby. Pause by hand still works. Sleep and wake follow ADR 0007 unchanged.
- **System service.**
  - The person runs one command: `sudo "<app>/Contents/MacOS/aviaryd" service-install`. The app and the CLI show this command for copying, and neither ever runs `sudo`.
  - The command writes `/Library/LaunchDaemons/<label>.plist` with `UserName` set to the person (from `SUDO_USER`) and loads it into the `system` domain.
  - `service-uninstall` reverses it.
  - A Debug build refuses to install, because a Debug daemon accepts any XPC peer of the same user (review note N4).
  - `SMAppService.daemon` would avoid `sudo`, but it needs a signed app (M11). It is a later option, not part of this plan.
- **Before login.** The VM, the gateway and the containers start. The agent starts once the keychain opens. Until then, a request to a rule with a credential gets 503 and a `waiting-for-login` host event is recorded. This is the default the plan proposes; owner decision 5 can change it.

### 1.4 Spike first (needs a real VM; the reboot part needs the owner)

| Item | Must prove |
|---|---|
| S3-1 | A Virtualization.framework VM starts from a LaunchDaemon with `UserName` before login, with FileVault off. |
| S3-2 | The app can reach the daemon's Mach service in the `system` domain over XPC from a login session, and `PeerPolicy` sees the right peer. |
| S3-3 | Before login, a read from the keychain fails cleanly (no hang, no prompt), and the same read works after login without a restart of the daemon. |
| S3-4 | A VM disk clone kept across a daemon restart boots again, and the guest says hello with the same protocol. |
| S3-5 | The data folder lock prevents a second daemon (the gui job) from opening `~/.aviary` while the system job runs. |

### 1.5 Tasks

| Id | Package | Files | What | Tests | Kind |
|---|---|---|---|---|---|
| K1 | `daemon/aviaryd/Config` | `schemas/config-project-v1.schema.json`, `schemas/defs-v1.schema.json`, `Config/Generated/SchemaChecks.swift`, new `Config/Meaning/RestartChecks.swift`, `Config/Effective/EffectiveConfig.swift` | The keys `run.keepRunning` and `run.restart`, with their levels and defaults | Schema accept and refuse; wrong level refused; default `after-restart` | builder |
| K2 | `daemon/aviaryd/Storage` | new `Schema/Migration0009.swift`, `Schema/SchemaVersion.swift`, `Records.swift`, `RunQueries.swift` | Schema 9: `keep_running`, `restart_rule`, `restart_count`, `restart_window_start`, and `vm_disk_kept` on runs | Migration from 8 keeps every row; a query lists only keep-running runs | builder |
| K3 | `shared/AviaryKit` XPC | `XPC/RunTypes.swift`, `XPC/ProtocolVersion.swift`, `XPC/AviaryDaemonProtocol.swift`, `XPC/XPCInterface.swift` | XPC 29: `StartRunRequest.keepRunning` and `.restart`; `RunSummary.keepRunning` and `.restartRule`; the calls `setKeepRunning(runId, on, rule)` and `serviceStatus()` | An old reply decodes; an unknown rule reads as absent | builder |
| K4 | `daemon/aviaryd/VM` | `VMManager.swift` (`recoverAfterRestart`), `DiskOps.swift`, `AviaryVM.swift` | Keep a keep-running run's disk clone across a restart and hand it to a named run | Negative: a clone whose run was stopped or deleted is removed, never kept; a clone is handed over once only; a missing clone gives a clear failure | builder-boundary |
| K5 | `daemon/aviaryd/Runs` | `RunCoordinator.swift` (`recover`, `recoverOne`, `startRun`), `RunParts.swift`, `LiveRunParts.swift` | Continuation in the chain: carry the workspace and disk, use `continueArgs`, apply the restart limit and the 5 GB rule | Negative: a run stopped by the person never comes back; a project root whose identity changed (`ShareRoot`) is refused; the limit holds; no restart below 5 GB | builder-boundary |
| K6 | `daemon/aviaryd/Runs` | `StandbyClock.swift`, `RunSession.swift`, `RunCoordinator.swift` (agent exit) | No standby for keep-running runs; `always` on agent exit or VM crash; the 503 and `waiting-for-login` before login | Standby skipped; Pause by hand works; an exit under `never` ends the run | builder |
| K7 | `daemon/aviaryd/Daemon` | `ForegroundCommands.swift`, new `Daemon/SystemService.swift` | `service-install` and `service-uninstall` as root: check `SUDO_USER`, refuse a Debug build, write the plist with `O_EXCL`/`O_NOFOLLOW` as root:wheel 0644, run `launchctl bootstrap system` | Negative: refused when not root; refused without `SUDO_USER` or with `SUDO_USER=root`; refused when the plist path is a link; refused for a daemon path that is not the running binary; a label with odd characters is refused | builder-boundary |
| K8 | `daemon/aviaryd/Daemon/Service` | `LiveServeServices.swift`, `DaemonAPI.swift`, `ProjectSettings.swift` | Handlers for XPC 29; the two keys join the `setProjectSetting` list | Unknown key still refused; `setKeepRunning` on an ended run refused | builder |
| K9 | `apps/Aviary/Core` | `DaemonSupervisor.swift` (`jobOwner`, `startLocked`), `DaemonRetry.swift`, `AppModel.swift` | Know the system job: do not start the gui job while it runs, and never boot it out. This also closes review item S1 for this case | Fake `launchctl print` output for the system domain; no bootout of a job the app does not own | builder |
| K10 | `apps/Aviary/Features` | `Runs/RunSettingsTab.swift`, `Runs/SessionSettingsView.swift`, `Settings/SettingsPage.swift`, new `Settings/SystemServiceSection.swift`, `Core/Sources/RunSettingsModel.swift` | Keep running toggle and restart rule on the run; Settings row with the service state and the command to copy; the notice text | Render images light and dark; notice text matches 1.2 | builder |
| K11 | `cli/aviary` | `Run/RunCommand.swift`, `Run/SettingsCommand.swift`, new `ServiceCommand.swift`, `AviaryCLI.swift`, `Completion/CompletionValues.swift` | `--keep-running`, `--restart`, and `aviary service status` (prints the `sudo` line, never runs it) | Golden text plain and styled; notice printed | builder |

### 1.6 What stays unverifiable without the owner

- A real Mac restart.
- The `sudo` command on his Mac.
- Behaviour with FileVault on and off.
- The time from boot until a run is back.

## 2. Feature 1: live folder

### 2.1 Goal

A second workspace kind sits beside "copy with review and approve". The project folder itself is shared into the VM and the agent writes to it directly. There is no approve step, and the changes stay in the folder for `git diff` on the Mac.

The person chooses it per project or per run, in Settings and in the CLI. The specification's key is reused: `run.filesystem.mode: direct`. On screen it is called "Live folder", and the other kind "Copy with review".

### 2.2 Security promise

What it keeps:

- The agent runs in its own VM.
- Network rules and recording through the gateway.
- Keys that Aviary holds stay on the Mac (placeholders only).
- Forbidden roots checked by identity (A8, FS-11), and the link swap check (FS-12).
- Configuration files inside the project are never read (FS-17).

What it loses:

- Review, apply and undo. The project is the workspace.
- Exclusions (`run.security.exclude`). The agent reads `.env`, keys and anything else in the folder.
- Protection from the person's own tools. Git hooks, npm scripts, build tools and editor tasks may run what the agent wrote, on the Mac and as the person, even during the run.
- The C39 "Mac copy changed" notice. It has no meaning when the Mac copy is the workspace.

Notice text. The app shows it as a sheet before the first live-folder run of a project and when the setting is saved. The CLI prints it and needs `yes`, or `--yes` when there is no terminal:

> Live folder: the agent writes straight into <project path>.
> There is no review, no apply step and no undo. Use git to see and undo changes.
> Your own tools may run what the agent wrote, on this Mac and as you: git hooks, npm scripts, build tools, your editor's tasks. This can happen while the run is going on.
> The agent can read every file in the folder, also .env files and keys. A copy leaves them out; a live folder does not.
> Keys that Aviary holds stay on this Mac, and the network rules still apply.

After the notice, two lists, each shown only when not empty:

- "Files the agent can read that may hold secrets: ..." (FS-14)
- "Files with more than one name. Writing them changes the same file elsewhere on this Mac: ..."

The run page carries the badge "Live folder: no review".

### 2.3 How each open finding is answered

ADR 0006 and amendment part E list three findings. The FS rows come from `docs/traceability.md`.

| Finding | Answer | Stays a limit? |
|---|---|---|
| Part E 1: goal G2 and spec 2.6 must exclude it ("anything your own tools later run from the folder runs on your Mac as you") | C63 adds this sentence to G2 and 2.6 for live folders. The notice says it in plain words. The run end flags changed `.git/hooks`, `package.json` scripts, new executable files and new setuid or setgid bits (FS-15, extended) | Yes. Aviary cannot stop the Mac's own tools |
| Part E 2: hard links reach files outside the project | Before start, the daemon walks the project without following links and lists regular files with more than one link (`st_nlink > 1`), `.git/objects` included. Proposed default: start is refused with the list, and the person can confirm (app button; CLI `--accept-hard-links`). The guest cannot make a link to a file outside the share | Yes, for hard links made on the Mac during the run |
| Part E 3: empty mount-point folders appear in the real project | VM-local folders (`run.filesystem.vmLocal`, for example `node_modules`) need a mount point in the share. The daemon creates the missing ones itself before start, records them in the run, and removes each one at run end and in recovery if it is still empty. The banner names them | No |
| FS-3: one share, host root is the project root | The share's folder is the project root after the `ShareRoot` checks. Files given to a run and further folders are off in live mode unless owner decision 2 chooses a second share | No |
| FS-4: changes visible within 1 second, with host trust | virtiofs writes reach the Mac directly. The file history (C29) watches the project with `lstat` and no link following | Measured in the spike |
| FS-7 for live mode: links the agent makes are never followed on the Mac | Aviary's own host code (watcher, diff, run-end scan) reads with `lstat` and `O_NOFOLLOW`. The person's own tools may follow links | Yes, for the Mac's tools |
| FS-10: FIFO, device and setuid in the share | The run-end scan lists new FIFOs, devices, and setuid or setgid bits | Listed, not removed |
| FS-13: two live runs on one project | A second live run on the same project (by identity) is refused. A copy run started while a live run is active warns that its copy may hold half-written files | No |
| FS-14: secret files listed before start | The list uses the exclusion patterns of `run.security.exclude` and the token-URL check, against the real folder | No |
| FS-15: changed hooks and `package.json` flagged at run end | A run-end event plus a row on the run page | No |
| ADR 0007 TODO-1: half-written files after a crash | Amendment to ADR 0007: after a crash of the VM or the daemon, the run lists the files written in its last 10 seconds as "may be incomplete". Nothing is restored | Yes, nothing is undone |
| Review notes N1 and N2 | N1 (`run.env` values reach the guest) is unchanged. N2 widens: the whole project, not only further folders, may hold credential files. The notice says so | Yes |

The Changes tab of a live run shows the diff against a start baseline, read-only. The baseline is taken with the clone walk as today, which costs no extra disk on APFS. There is no Apply, Discard or Undo.

The profiles `direct` and `full-access` stay refused by `VersionGate`, and the section `run.filesystem.direct` stays refused. Only the mode key opens. Any change to that is a separate amendment.

### 2.4 Records needed

- **C63:** the mode key opens, plus every ruling in 2.3.
- **ADR 0006 amendment:** the Filesystem row moves Direct mount into the product.
- **ADR 0007 amendment:** TODO-1 as above.
- **Guest protocol 8:** `configureRun.workspaceLayout` (`copy` or `live`) and the list of mount points the host made. A guest of protocol 7 is refused for live runs with "This run's image is older than live folders. Start the run again to rebuild it."
- **XPC 30:** `StartRunRequest.filesystemMode`; `RunSummary.filesystemMode`; a new call `checkLiveFolder(projectRoot)` that returns the secret list, the hard-link list and the mount points before start.
- **Storage:** no change expected. The mode lives in the frozen effective configuration.

### 2.5 Spike first (real VM)

| Item | Must prove |
|---|---|
| S1-1 | virtiofs with the project root as share: a write from the guest shows on the Mac within 1 s (FS-4). Times and owners as expected; the guest cannot change the Mac owner |
| S1-2 | A bind of a VM-local folder onto a pre-made mount point in the share works, and nothing else appears in the project |
| S1-3 | Hard-link behaviour over virtiofs: writing a file with two names changes the other name too |
| S1-4 | `git status` on the Mac during a run sees the agent's changes, and `.git/index.lock` from both sides fails cleanly, never with a broken index |

### 2.6 Tasks

| Id | Package | Files | What | Tests | Kind |
|---|---|---|---|---|---|
| L1 | `daemon/aviaryd/Config` | `Meaning/VersionGate.swift` (rows `filesystem-direct`), `Meaning/VolumeChecks.swift`, `Effective/EffectiveConfig.swift`, `schemas/config-project-v1.schema.json` | Open `run.filesystem.mode: direct` only; refuse `direct` together with `run.filesystem.volumes` (decision 2) | `direct` profile and `run.filesystem.direct` still refused; mode accepted at P and R | builder |
| L2 | `daemon/aviaryd/Workspace` | new `LiveFolderScan.swift`, `ShareRoot.swift` (`Kind.project` use), `Exclusions.swift`, `FolderAccess.swift`, tests | The start scan: secret list (FS-14), hard links, mount points to create; every walk with `lstat` and no following | Negative: a link to `~/.ssh` is not followed; a file with `nlink 2` is listed; a forbidden root is refused (FS-11); a root swapped for a link is refused (FS-12) | builder-boundary |
| L3 | `daemon/aviaryd/VM` | `LinuxConfig.swift` (`directorySharingDevices`), `ConfigInspection.swift` (`Expectation`), `VMManager.swift` | The share device points at the checked project root for a live run | Negative: an expectation whose folder differs from the checked root is refused; no second device in live mode; a forbidden root never reaches `VZSharedDirectory` | builder-boundary |
| L4 | `shared/AviaryKit` Guest and `guest/linux/internal/proto`, `run` | `Guest/ControlMessage.swift`, `proto/run.go`, `run/configure.go` (`configure`, `planVMLocal`), fixtures | Guest protocol 8: bind `/mnt/share` onto the project path, mount VM-local folders on host-made points, never `mkdir` in the share | Negative: a mount point outside the project path is refused; a guest on protocol 7 is refused for live; the shared fixtures match on both sides | builder-boundary |
| L5 | `daemon/aviaryd/Runs` | `RunCoordinator.swift` (`launch`), `LiveRunParts.swift`, `RunParts.swift`, `RunBanner.swift` | Live start path: no workspace copy, baseline only, C39 watcher off, FS-13 refusal, removal of mount points at end and in `recoverOne` | Negative: a second live run on the same project is refused; a mount point that is no longer empty is kept | builder-boundary |
| L6 | `daemon/aviaryd/Changes` | `Service/*`, `Plan/*` (change set kind), `MacCopy/*` | A read-only change set of kind `live`: no Apply, Discard or Undo; run-end report (FS-15, FS-10 list); the TODO-1 "may be incomplete" list | Negative: Apply, Discard and Undo on a live change set are refused at the service | builder-boundary |
| L7 | `shared/AviaryKit` XPC and `Daemon/Service` | `XPC/RunTypes.swift`, `XPC/ProtocolVersion.swift`, `XPC/XPCInterface.swift`, `Service/LiveServeServices.swift`, `Service/ProjectSettings.swift` | XPC 30 and `checkLiveFolder`; `run.filesystem.mode` joins the `setProjectSetting` list | An old reply decodes; a path with a control character is refused | builder |
| L8 | `apps/Aviary/Features` | `Runs/RunSettingsTab.swift`, `Projects/*`, `Runs/RunChangesContent.swift`, new `Runs/LiveFolderNotice.swift`, `Core/Sources/RunSettingsModel.swift` | Workspace choice per project and run; notice sheet with exact text and lists; badge; read-only Changes tab | Render images; notice text matches 2.2 | builder |
| L9 | `cli/aviary` | `Run/RunCommand.swift`, `Run/SettingsCommand.swift`, `Run/RunSupport.swift`, `Completion/CompletionValues.swift` | `--workspace copy|live`, `--accept-hard-links`, the notice and `yes` or `--yes` | No terminal and no `--yes`: refused with exit status of a usage error | builder |
| L10 | `tests/integration/runner` | new `LiveFolderScenarios.swift`, `Scenario.swift` | Scenario `run-live-folder`: FS-3, FS-4, FS-13, FS-14, FS-15, mount points gone at end | Runs on a real VM | builder |

### 2.7 What stays unverifiable without the owner

- A live run on his real project, with his editor and git client open.
- Whether the notice reads clearly to him.

## 3. Feature 2: containers in the VM

### 3.1 Goal

Docker runs inside a run's own VM, so several containers can talk to each other while all their outside traffic still goes through Aviary's gateway and shows in the traffic pages. Published ports reach the Mac on loopback, and allowlist presets give a starting set of rules.

### 3.2 Security promise

What it keeps:

- The VM is still the boundary.
- Every packet that leaves the VM goes through the gateway, so container traffic is filtered, recorded and given credentials like the agent's.
- The `agent` user still has no root and no sudo. The engine is rootless and runs as `agent`. `agent` is not in the `docker` group, which C58 and `guest/linux/internal/clean/session.go` treat as an admin group.
- Guest ports below 1024 stay root-only (amendment A1). `net.ipv4.ip_unprivileged_port_start` is never lowered, and vsock binds below 1024 stay refused for `agent`.

What it loses:

- Traffic between containers inside the VM never leaves the VM and is not recorded.
- The gateway sees container traffic as the run's traffic, with no container name.
- A container image that does not trust the run CA fails on HTTPS in allowlist mode. Aviary can offer the CA but cannot force it into every image.
- UDP stays blocked (ADR 0006).

Notice text, in the app when containers are turned on and in the CLI for `--containers`:

> Containers run inside this run's VM. Their traffic to the internet goes through Aviary's gateway and is recorded as this run's traffic, not per container. Traffic between containers inside the VM is not recorded. A container that does not trust Aviary's certificate at /etc/aviary/ca.pem cannot reach HTTPS hosts in allowlist mode.

### 3.3 Rulings this plan proposes (amendment C64)

- **The engine.** A rootless container engine for `agent`, from the Ubuntu archive so the build allowlist does not grow. The spike chooses between rootless Docker (`docker.io` with `rootlesskit`) and Podman with its Docker-compatible CLI, by which one gives Compose and works rootless on the base image.
- **Where it lives.** The engine is in the base image of each agent, and off unless `run.containers.enabled` is true (levels G, P, R). This follows owner decision 4.
- **Run CA.** The CA is written to `/etc/aviary/ca.pem`. The engine's default container settings mount it and set `SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS` and `REQUESTS_CA_BUNDLE`. The engine itself trusts it for image pulls.
- **Ports.** Published ports reuse C41 unchanged. A container port published inside the VM listens in the VM, and the guest dials `127.0.0.1:<port>` as today. The person lists the port in `run.ports`. Mac loopback only.
- **Presets.** New key `run.network.presets`, a union over G, P and R, with bundled lists in `Config/Defaults/BuiltInLists.swift`: `docker-hub`, `npm`, `pypi`, `github`, `go-modules`, `ubuntu-apt`. A preset only adds allow rules. It never adds a bypass host (C43), so the record stays full (review note N3).
- **Disk.** Container images use the VM's disk. ADR 0007 is unchanged: the 2 GB pause and the 5 GB start rule cover the growth. The run size (C32) counts the clone. Docker images pulled in an image session stay in a golden image (C58), which is the intended way to avoid pulling at each run.

### 3.4 Records needed

- **C64.**
- **Guest protocol 9:** `configureRun.containers` (start the engine for `agent`, CA path).
- **XPC 31:** `StartRunRequest.containers`; `RunSummary.containers`.
- **Config schema:** the two keys.
- **Storage:** no change.

### 3.5 Spike first (real VM)

| Item | Must prove |
|---|---|
| S2-1 | The engine installs from the Ubuntu archive under the build allowlist and runs rootless as `agent` |
| S2-2 | Two containers on a user network reach each other by name; Compose works |
| S2-3 | Container egress shows in the gateway's records; DNS goes through `dnsgate`; IPv6 and UDP do not leave |
| S2-4 | With the CA offered as in 3.3, `curl` in an Ubuntu container and `npm` in a Node container pass in allowlist mode |
| S2-5 | Negative: from a container, a bind to vsock 1018 or 1019 fails, and `ip_unprivileged_port_start` is still 1024 |
| S2-6 | `docker run -p 8080:80` is reachable through C41 on the Mac |
| S2-7 | Base image growth, and a free VM disk after pulling a typical image |

### 3.6 Tasks

| Id | Package | Files | What | Tests | Kind |
|---|---|---|---|---|---|
| D1 | `imagebuilder` | `templates/base-user-data.tmpl`, `internal/fetch/source.go` if a package list lives there | Install the chosen engine, `uidmap`, `subuid`/`subgid` for `agent`; no `docker` group; sysctl untouched | Negative: the rendered template adds `agent` to no admin group and sets no `ip_unprivileged_port_start` | builder-boundary |
| D2 | `guest/linux/internal/provision` | `ca.go`, `network.go`, new `containers.go`, tests | Write `/etc/aviary/ca.pem`; engine defaults for CA, env and DNS; start the rootless engine for `agent` only when asked | Negative: nothing starts without the flag; files are root-owned 0644 | builder-boundary |
| D3 | `guest/linux/internal/clean` | `session.go`, `session_test.go`, `clean.go` | The C58 seal check also refuses a lowered `ip_unprivileged_port_start`, and an engine socket for `agent` that belongs to root | Negative cases for each | builder-boundary |
| D4 | `shared/AviaryKit` Guest and `guest/linux/internal/proto`, `run` | `Guest/ControlMessage.swift`, `proto/run.go`, `run/configure.go`, fixtures | Guest protocol 9 with the `containers` field | A guest of protocol 8 gets "This run's image is older than containers. Start the run again to rebuild it."; fixtures match | builder-boundary |
| D5 | `daemon/aviaryd/Config` | `Defaults/BuiltInLists.swift`, `Meaning/NetworkChecks.swift`, `Effective/EffectiveConfigBuilder.swift`, `schemas/defs-v1.schema.json`, `schemas/config-project-v1.schema.json` | `run.containers.enabled`, `run.network.presets` and the six lists | Negative: an unknown preset is refused; a preset never makes a bypass or opens a denied host | builder |
| D6 | `daemon/aviaryd/Runs` | `RunCoordinator.swift` (`launch`), `LiveRunParts.swift`, `RunBanner.swift` | Pass the flag and presets; host event `containers-started`; banner line | The flag is off by default | builder |
| D7 | `shared/AviaryKit` XPC, `Daemon/Service`, `apps/Aviary/Features` | `XPC/RunTypes.swift`, `XPC/ProtocolVersion.swift`, `Service/ProjectSettings.swift`, `Runs/RunSettingsTab.swift`, `Runs/RunNetworkTab.swift` | XPC 31; containers toggle and preset picker; notice; Network tab note about traffic between containers | An old reply decodes; render images | builder |
| D8 | `cli/aviary` | `Run/RunCommand.swift`, `Run/SettingsCommand.swift`, `Completion/CompletionValues.swift` | `--containers`, `--preset` | Golden text | builder |
| D9 | `tests/integration/runner` | new `ContainerScenarios.swift`, `Scenario.swift` | Scenario `run-containers`: S2-2, S2-3, S2-5, S2-6 on a real VM | Runs on a real VM | builder |

### 3.7 What stays unverifiable without the owner

- His own Compose projects.
- Pulls from private registries that need his credentials.

## 4. Feature 4: Docker Sandboxes (`sbx`) as a second engine

### 4.1 Goal

A person can pick Docker Sandboxes as the engine in Settings or with `--engine sbx`, for a run or as the default. Aviary drives sbx through its CLI and JSON output (research option A), and it tells the person plainly what they lose. Option B (sbx with Aviary's gateway as its upstream proxy) is not built.

### 4.2 Spike first (the owner runs it after `sbx login`)

The commands are those of research section 10, in that order. Record the exit code and stdout of each, and whether each matches.

| Command | Must prove |
|---|---|
| `sbx settings set telemetry.disabled true` | Telemetry can be turned off, and the setting stays off after a restart of the sbx daemon |
| `sbx policy init deny-all`, `sbx create`, `sbx run -d` | A detached sandbox from a script, with no terminal and no prompt |
| `curl` to example.com, then `sbx policy approval ls --json` | An unmatched request is blocked and becomes an approval request that can be read as JSON |
| `sbx policy allow network example.com --sandbox`, then `curl` | A per-sandbox rule takes effect without a restart |
| Allow `GET /zen`, then `POST /zen` | Method and path rules narrow a host and are enforced |
| `sbx policy log --json --limit 0` | The fields `host, proxy_type, rule, reason, count, first_seen, last_seen` are present as the research says |
| `sbx events --json` while a request runs | Whether events carry per-request data (the research guesses not) |
| `docker run --rm hello-world` inside | Docker inside the sandbox works under deny-all plus the needed allows |
| `dig`, `nc -u` | DNS goes through sbx's resolver; UDP is off |
| `sbx ls --json`, then a Mac restart, `sbx daemon status`, `sbx ls` | Whether a detached sandbox comes back after a restart |
| Clean-up block | `sbx rm --force` and `sbx policy init balanced` leave no sandbox behind |

Added items the plan needs:

| Item | Must prove |
|---|---|
| X-S1 | `sbx secret set` with the value on stdin and `--sandbox` works, and `sbx secret rm` removes it |
| X-S2 | `sbx exec -it` under a pty gives a usable terminal (resize, Ctrl-C) |
| X-S3 | A sandbox can mount a folder Aviary chose (a run's workspace copy) at the project path |
| X-S4 | A per-sandbox "allow every host" exists for open mode without changing the global policy |
| X-S5 | The sbx version Aviary tested is readable, so Aviary can refuse an untested version |

Option B's upstream test is not run unless the owner asks.

### 4.3 Security promise and notice

What it keeps:

- The agent is in a microVM.
- Review and undo, because Aviary still builds the workspace copy and mounts that copy, not the project.
- Placeholders in the sandbox for built-in services.
- Host and path rules, translated.

What it loses: see the table in 4.7.

Notice text. The app shows it when sbx is chosen in Settings and before the first sbx run; the CLI prints it and needs `yes` or `--yes`:

> Docker Sandboxes runs this agent in Docker's own sandbox, not in Aviary's VM, and Docker's proxy, not Aviary's gateway, decides its network access.
> Aviary turns its rules into sbx rules. A rule sbx cannot express stops the run before it starts.
> Keys you give the run are stored by sbx in the macOS Keychain for this run and removed when it ends.
> Aviary sees only a count of connections per host. It does not see requests, model calls, tokens or cost.
> sbx needs a Docker account. Docker collects usage data unless you turn it off.
> sbx is closed source, and Docker marks some of its features as experimental.

### 4.4 The engine boundary in the daemon

- A new package, `daemon/aviaryd/Engine`, holds a protocol `RunEngine` with these parts:
  - `capabilities` (a fixed set: trace, firewall ranges, bypass hosts, standby, shells, inbox, golden images, live folder, containers, ports);
  - `prepare`, `start`, `attachTerminal`, `openShell`, `publishPorts`, `importFiles`, `stop`, `networkSummary`, `recover`.
- `AviaryVMEngine` wraps today's path (`VMManager`, `RunGateway`) with no change in behaviour.
- `SbxEngine` drives the sbx CLI only, never its private socket.
  - Every call is an argument array with a timeout.
  - JSON is parsed strictly. A field that is missing or of the wrong type stops the run with "sbx gave an answer Aviary does not understand".
  - Exit codes 125 and 127 are reported as such.
  - A version outside the tested range is refused.
- `RunCoordinator` asks the engine for its capabilities before start. A run that asks for a missing capability is refused with the name of the feature, never quietly dropped.
- Configuration: a new key `engine` (`aviary` or `sbx`, levels G and R).

### 4.5 Translating Aviary's rules to sbx policy

| Aviary rule | sbx form | When it cannot be expressed |
|---|---|---|
| Allow host (`run.network.allow`) | `sbx policy allow network HOST --sandbox <name>` | none |
| Method and path limits | `--method`, `--path`, `--query` on that rule | Aviary's path grammar (B2) has forms sbx lacks: the run is refused |
| Request schema (model API checks) | none | Dropped only in open mode, as C12 already allows; refused in allowlist mode |
| Deny host (`run.network.deny`) | `sbx policy deny network HOST --sandbox` | none |
| `run.network.blockAddresses`, country rules (C42) | none | Refused |
| Bypass hosts (C43) | none known | Refused |
| MCP allowlist (C46) | Host rules only | Path parts refused |
| Open mode | Per-sandbox allow-all, if X-S4 proves it exists | Refused when it does not |
| Credential on a rule | `sbx secret set <service> --sandbox`, value on stdin; custom secrets only if the owner accepts an experimental feature | The linked sign-in (C53) is refused on sbx |
| Live switch of mode (C17) | Rule changes apply at once | none |

Global sbx policy is never changed by Aviary. All rules are per sandbox, and sandboxes are named `aviary-<run id>`.

### 4.6 What the traffic pages show for an sbx run

- The run's Network tab and the all-agents Network page show one row per host: host, allowed or blocked, rule, reason, count, first seen and last seen. The data comes from `sbx policy log --json --limit 0`, polled every 5 seconds, and is stored as `host-summary` events.
- The columns for method, path, status, bytes and timing read "Not reported by this engine".
- The map is empty with "sbx does not report addresses".
- Activity shows no token or cost totals for the run, with the same sentence.
- The trace page shows the terminal and file changes (the workspace is on the Mac) and no model-call rows.

### 4.7 With sbx you lose (table for the UI)

| With Aviary's VM | With sbx |
|---|---|
| Each request recorded: method, path, status, size, timing | A count per host only |
| Model calls decoded: prompts, tool calls, tokens, cost | Not seen |
| Map of the places the run connected to | Not available |
| Aviary's own DNS gate, firewall by address, range and country | sbx's resolver and host rules only |
| Bypass hosts (C43) | Not available |
| Keys held in Aviary's memory and keychain item only | Keys in an sbx Keychain item for the run |
| Sign-in linked to Claude Code on this Mac (C53) | API key only |
| Standby and Pause (C31) | Not available |
| Golden images (C58) | Not available |
| No account, no data sent to anyone | A Docker account; Docker telemetry unless turned off |
| Open code that Aviary builds and tests | A closed product that can change between releases |

### 4.8 Records needed

- **ADR 0009:** a second engine, its capability rule, and that option B is not built.
- **C65:** the `engine` key, the translation table, the host-summary event kind, and the notice.
- **XPC 32:** `StartRunRequest.engine`; `RunSummary.engine`; `engineStatus()` (sbx found, version, signed in, telemetry off).
- **Storage schema 10:** `engine` and `sandbox_name` on runs.

### 4.9 Tasks

| Id | Package | Files | What | Tests | Kind |
|---|---|---|---|---|---|
| X1 | `daemon/aviaryd/Engine` (new) | `RunEngine.swift`, `EngineCapabilities.swift`, `AviaryVMEngine.swift`, tests | The protocol and the adapter over today's path | Today's run tests pass through the adapter unchanged | builder-boundary |
| X2 | `daemon/aviaryd/Engine` | `Sbx/SbxCommand.swift`, `Sbx/SbxJSON.swift`, `Sbx/SbxVersion.swift`, tests | Process runner and strict JSON parsing; version gate | Negative: drifted JSON refused; a name with spaces or `--` never becomes a flag; timeout kills the child; fuzz the JSON reader | builder-boundary |
| X3 | `daemon/aviaryd/Engine` | `Sbx/SbxPolicy.swift`, tests | Translation of 4.5 | Negative: each "cannot be expressed" row refuses the run; deny always emitted; no global policy command is ever built | builder-boundary |
| X4 | `daemon/aviaryd/Engine` | `Sbx/SbxSecrets.swift`, tests | Secrets per sandbox on stdin; removal at end, on failure and in recovery | Negative: the value is never in argv, logs or events; removal runs on every failure path; C53 refused | builder-boundary |
| X5 | `daemon/aviaryd/Gateway` and `Storage` | `RecordSink.swift`, `EventAppend.swift`, `Records.swift`, new `Schema/Migration0010.swift`, `Schema/SchemaVersion.swift` | `host-summary` events from the policy log; schema 10 | Counts never go down between polls; a row for an unknown sandbox is dropped | builder-boundary |
| X6 | `daemon/aviaryd/Runs` and `Config` | `RunCoordinator.swift`, `RunParts.swift`, `Config/Meaning/VersionGate.swift`, `schemas/config-global-v1.schema.json` | Pick the engine; capability gate; the `engine` key | Negative: a run with blocked addresses on sbx is refused with the feature named | builder |
| X7 | `shared/AviaryKit` XPC, `Daemon/Service` | `XPC/RunTypes.swift`, `XPC/ProtocolVersion.swift`, `XPC/XPCInterface.swift`, `Service/LiveServeServices.swift` | XPC 32 and `engineStatus` | An old reply decodes | builder |
| X8 | `apps/Aviary/Features` | `Settings/SettingsPage.swift`, new `Settings/EngineSection.swift`, `Runs/RunNetworkTab.swift`, `AllNetwork/*`, `Runs/RunTracePage.swift` | Engine choice with notice and the 4.7 table; badge; "Not reported by this engine" | Render images; text matches 4.3 and 4.7 | builder |
| X9 | `cli/aviary` | `Run/RunCommand.swift`, `Run/NetworkCommand.swift`, new `EngineCommand.swift`, `AviaryCLI.swift` | `--engine`, `aviary engine status`, notice and `--yes` | Golden text | builder |

### 4.10 What stays unverifiable without the owner

- Everything that needs `sbx login`: the spike, a real sbx run, behaviour after a restart.
- Docker's terms for driving sbx from another product (research section 8, open).

## 5. How the app shows coming soon

Nothing in this plan changes the app now. If the owner asks, a disabled choice with the label "Coming soon" could appear in three places:

| Place | Choice |
|---|---|
| Run Settings tab and Projects, Workspace row | "Copy with review" (on) and "Live folder" (disabled, Coming soon) |
| Settings, a new Engine row | "Aviary VM" (on) and "Docker Sandboxes" (disabled, Coming soon) |
| Run Settings tab and the run's session panel | "Keep running" toggle (disabled, Coming soon) |

Showing them is a separate small task in `apps/Aviary/Features` (two or three files, builder, render images). The CLI would print nothing for them. Do not assume it is wanted. Amendment C4 once had a "Coming soon" group that phase A of the premium plan removed from the sidebar.

## 6. Critical files for the first sessions

- `daemon/aviaryd/Runs/RunCoordinator.swift` (`recover`, `recoverOne`, `launch`, `startRun`)
- `daemon/aviaryd/VM/LinuxConfig.swift` and `daemon/aviaryd/VM/ConfigInspection.swift`
- `daemon/aviaryd/Workspace/ShareRoot.swift` and `daemon/aviaryd/Workspace/WorkspaceBuilder.swift`
- `daemon/aviaryd/Config/Meaning/VersionGate.swift`
- `apps/Aviary/Core/Sources/DaemonSupervisor.swift`

## Environment block and Remote Control (owner's request, 6 December 2026)

Recorded, not planned. At the top of the session sidebar, an Environment block as in the
Claude app: the machine, the project folder with its path, the git branch, and a Remote
Control switch. For Claude Code and Codex the switch turns on the agent's own remote control
feature. An agent without one (for example OpenCode, if it is added) shows no switch.
Open before planning: how each agent turns remote control on inside the VM, which account
sign-in it needs (Vault first), and which hosts the gateway must allow.

## Agent browser (owner's request, 7 December 2026)

Recorded, not planned. For a later version. Decision record: `docs/adr/0009-agent-browser-cookies-in-gateway.md`.

### Decided by the owner

- Each agent has exactly one browser tab, no more. The tab runs a Chromium inside the run's
  VM, apart from the person's own Chrome. The agent controls it from inside the VM.
- The person can take over the same tab at any time and work in it. How far the agent may go
  in the browser is the person's choice; there is no fixed default level.
- The tab opens `https://iraven.io` by default.
- No named browser profiles. The session cookies live outside the VM, like tokens: the
  gateway holds them on the Mac and injects them. The Chromium profile in the VM is thrown
  away at the end of every run.
  - The gateway takes each HttpOnly cookie out of `Set-Cookie` before the response reaches
    the VM, keeps it, and adds it to later requests that match it. Chromium never sees it, so
    the agent cannot read or send it out.
  - Cookies that page scripts must read (not HttpOnly, for example a CSRF token) stay in the
    browser for the run, or a site breaks.
  - Not covered: sign-in tokens a site keeps in localStorage or IndexedDB. They stay in the
    run's browser and go with it.
- Each kept cookie has a scope: this run, this project, all projects. Direction: what a
  project's session saves is saved for all projects as well, automatically. "This run" is
  sealed: nothing comes into it and nothing goes up from it. Permissions do not pass from a
  higher scope down to a lower one.
- The person chooses the scope at the Allow prompt: this run, this project, all projects.

### Safeguards proposed by the managing session (owner agreed)

- A cookie page lists what went up to "all projects", from which run, with an undo.
- The person names the sites whose cookies may go up to "all projects" at all.
- Reason: a page can trick an agent into signing in to an attacker's account; with automatic
  upward saving, every project would then use that account.
- The gateway's cookie rules (Domain, Path, Secure, SameSite, expiry) are security code: they
  get negative tests and an independent review.
- Chromium in the VM may not use QUIC, so all its traffic passes the gateway.

### Proposed answers to the owner's questions (not decided)

- Passwords: not kept in Chromium's password store. They stay in Aviary's credentials, and
  the agent types a placeholder. Today C79 never swaps a placeholder in a body, so filling a
  sign-in form needs a new amendment (swap only in a form body sent over https to the
  credential's own host) and an independent security review.
- Control: Chromium's DevTools Protocol (CDP), through a browser tool inside the VM (a
  Playwright or Chrome DevTools MCP server). It covers open, click, type, read the page,
  screenshots, console and network. One tab is enforced by closing any new tab or window.
- Exact decoded log: a CDP relay in the VM, owned by Aviary, not by the agent, writes each
  command as a `browser` trace event: page address, the element clicked (by its accessible
  name), text typed (masked in password fields), and a screenshot per step. Network rows
  already come from the gateway.
- The person in the same tab: the run page streams the tab (CDP screencast) and sends the
  person's mouse and keys. While the person holds the tab the agent's input is paused, and
  the log marks those steps as the person's.

Open before planning: the CDP relay and its trace event (trace contract change), the gateway
cookie jar (an amendment to the gateway part of the specification), the password amendment,
and the base image size with Chromium.

## Open requests (owner, 7 December 2026)

### Package registries for agents (done, 9ff630f)

Seen in a real run: the Skein agent could not install anything. The gateway allows only the
Anthropic hosts for Claude Code, so `pypi.org`, `files.pythonhosted.org` and `github.com`
returned 403, and the agent (rightly) refused to go around the block.

- A "Package registries" allow preset (PyPI, npm, GitHub over https) that the person can turn
  on per run or per project.
- A line in `AgentGuide.sandboxNote` (`daemon/aviaryd/Runs/AgentGuide.swift`): the VM is
  disposable, installing is expected, and a blocked host is reported to the person by name.
- Git over SSH from the VM has no key; say so in the guide or offer https.

### Copy from the terminal does not reach the Mac (done, 870f9d9, amendment C80)

Seen in a real run: selecting text in Claude Code shows "sent 4070 chars via OSC 52", but the
Mac's clipboard stays unchanged and the run page shows no "The agent copied" note. So
`TerminalClipboardGate.offer` (`apps/Aviary/Core/Sources/TerminalLink.swift`) refused it.

- Find why in a VM: whether the release of the drag reaches the event monitor of
  `RunTerminalTab.swift` (around line 483) and calls `noteGesture()`, whether the OSC 52
  arrives within the one-second window, and whether Claude Code wraps it (tmux passthrough).
- Fix it without weakening ruling L9: the guest still sets the clipboard only after the
  person's own gesture in that view.
- Workaround until then: hold Option while selecting, then press Command-C.
