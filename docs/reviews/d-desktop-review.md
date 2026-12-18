# Review of group D: Claude Desktop over SSH

Independent review, 18 December 2026. Commits eef27fc to 8fca2d6 and the uncommitted
`tests/integration/runner/RunDesktopSshScenario.swift`. Code was read, not run.

Summary: 2 blockers, 9 should-fix, 10 notes.

What holds: the guest listens on no TCP port; the gate is a vsock byte pipe; sshd runs with a
root-owned config and key, `AllowUsers agent`, no passwords, all forwarding off; the key line
is checked on both sides (prefix `ssh-ed25519 `, no control characters, so no key options);
XPC callers pass the existing team-ID peer check; roots are opened through `ShareRoot` with
the W rules (no dot folder, no `~/Library`, no `~/bin`, no link, owner checked, verified
again before the share); the guest refuses roots outside `/Users/`, overlapping roots and
non-empty or linked mount points; every folder on the path to a protected object is bound onto
itself, so the agent cannot rename a repository away from its binds.

## Blockers

### 1. Desktop runs have no start snapshot, no run-end list and no warning about the limits

- Where: `daemon/aviaryd/Runs/RunCoordinator.swift:1477` (snapshot only `if let root =
  directRoot`, nil for several roots), `:1850` (`s.request.directRoots == nil` skips
  `directEnd`); `apps/Aviary/Core/Sources/ClaudeDesktopModel.swift:44` (confirm text);
  `cli/aviary/DesktopCommand.swift` (enable text).
- Problem: C90 accepts that the binds "stop mistakes, not an agent that works against them"
  because the run-end list flags case aliases and protected names created later, and the
  confirmation says so. Plan 9.1 claims the same for D. In D neither exists, and the scope is
  every visible home folder, not one project. A hook written in a repo made during the run, a
  `.GIT/hooks` alias, or a `.git/hooks` folder created before the next 30 s scan is never
  reported. The confirm sheet only talks about `~/.ssh/config`.
- Fix: run the run-end check for each root (at least the protected-name and "can run on your
  Mac" part; a full snapshot of the home is not practical, so compare the protected names
  found at the end with those found by the first scan, folding case). Put the C90 limit and
  "the agent writes your real files with no undo" in the confirm sheet and in `aviary desktop
  enable`. Record it in C92.

### 2. The protect scan's folder budget is spent on the first roots, so `~/Sites` is never scanned

- Where: `guest/linux/internal/run/protectscan.go:32` (`maxScanDirs = 20000`, one budget for
  all roots), `:109-121` and `:136-138` (each pass starts again at root 0; truncation is
  logged and the pass returns nil).
- Problem: default roots are alphabetical (`Applications`, `Desktop`, `Documents`,
  `Downloads`, `Movies`, `Music`, `Pictures`, `Public`, `Sites`). On a normal Mac the first
  folders hold far more than 20,000 folders within depth 6, so every pass, the first one
  included, stops before `~/Sites`. The run starts "protected" with none of the person's
  repositories protected, and only the guest log says so.
- Fix: a budget per root, or rotate the starting root and resume where the last pass
  stopped; skip package folders (`*.photoslibrary`, `*.app`, `*.bundle`) and common bulky
  folders; let the first pass run to the end (or fail the start, or tell the person in the
  app) instead of returning success when truncated. Add a test with two roots where the
  first holds more than the budget.

## Should-fix

### 3. Large home folders are dropped silently, and each one is scanned three times per start

- Where: `daemon/aviaryd/Runs/RunCoordinator.swift:4010-4050` (`accept` opens each root
  through `ShareRoot` with its full scan, 200,000 entries), `daemon/aviaryd/Runs/DesktopRun.swift`
  `roots()` (a refused root is one log line), then `openDirectRoots` scans all again.
- Problem: `~/Sites` or `~/Documents` with `node_modules` trees easily passes 200,000
  entries; it is then left out of the Desktop run with only a daemon log line, which is the
  main use case. Each start scans every root twice (ProxyCommand waits, ConnectTimeout 120),
  and every Settings refresh (`desktopRoots`) scans them again and can raise the macOS prompt
  for Desktop, Documents and Downloads.
- Fix: open each root once per start and keep the descriptors; show refused roots and the
  reason in Settings; do not run the full scan for `desktopRoots()` (list only); decide in
  C92 how a big root is handled (higher limit for roots, or a scan that skips `node_modules`).

### 4. `~/Applications` and home toolchain folders are shared read-write by default

- Where: `daemon/aviaryd/Runs/DesktopRun.swift:31` (`excludedNames` = `Library`, `bin`).
- Problem: `~/Applications` holds programs the person opens; `~/go`, `~/miniconda3`,
  `~/anaconda3`, `~/flutter`, `~/google-cloud-sdk` and similar hold programs on the
  person's PATH. `~/bin` was excluded for exactly this reason (review S8 of W).
- Fix: exclude `Applications` (case folded) and any home folder that holds a folder on the
  person's PATH, or a fixed list of known toolchain folders; say so in Settings.

### 5. Desktop run and Direct runs refuse each other; a connection during the 30-minute end fails

- Where: `daemon/aviaryd/Runs/RunCoordinator.swift:2460-2475` (`openDirectRoots` throws
  `conflict` on the first overlapping root), `:3980` (`ensureDesktopRun`), `:4081`
  (`endDesktopRunIfIdle` clears `desktopRunID` and then awaits `stop`).
- Problem: while any W Direct run of a project under the home is running, Desktop cannot
  connect at all. While the Desktop run lives (30 minutes after its last connection), every
  W Direct run under the home is refused with a message that does not name the Desktop run.
  A connection that arrives while the idle end is stopping the run starts a second Desktop
  run, which fails with `conflict` because the first still holds `ProtectedRoots` until
  `finish`.
- Fix: in the Desktop run, leave out a root another run holds (one line, shown in Settings)
  instead of refusing the whole run; name the Desktop run in the W refusal; keep the stopping
  task and have `ensureDesktopRun` await it before starting a new run. Unit tests for both
  races.

### 6. The mcpOAuth scrub is tied to roots, not to SSH, and does not keep the token out

- Where: `guest/linux/internal/run/run.go:294` and `:777` (`watchMCPOAuth` only when
  `len(m.DirectRoots) > 0`); `guest/linux/internal/run/mcpscrub.go:43` and `:136-159`.
- Problem: a per-run gate (`aviary ssh-config <run>`, host `aviary-<run>`) gets no scrub. On
  the Desktop run the token stays on disk up to 30 s, and any `agent` process can read it the
  moment Desktop writes it (inotify), so plan 9.1 "a plugin's token must not land in the VM"
  is not met. The read-modify-rename can also drop a write Desktop made in between.
  `ReadFile` has no size limit on a file the agent controls (root process).
- Fix: start the scrub when `m.SSH != nil`; use inotify on `~/.claude` for an immediate
  scrub; cap the read size; state in C92 and the Settings text that a plugin token is
  readable by the agent for a moment (a known limit like the sign-in token).

### 7. Protections that disappear are never made again

- Where: `guest/linux/internal/run/protectscan.go:211` (`seen`), `protect.go` `extend`
  (skips `active` and `bound` entries).
- Problem: the maps are written once and never checked against the mount table. When a bind
  goes (the Mac renames a folder on the path; Linux detaches submounts of a dentry that fails
  revalidation), and the name later comes back (renamed back, or the same repo cloned again),
  the path is still "seen" and stays unprotected for the rest of the run.
- Fix: each pass already reads `/proc/self/mountinfo`; drop from `seen`, `active` and
  `bound` every path that is no longer a mount point, so it is protected again. Check the
  detach case once in a VM (`mv` on the Mac, then `findmnt` in the guest).

### 8. Moving the app breaks the connection while the app says "on"

- Where: `shared/AviaryKit/Sources/AviaryKit/Desktop/DesktopSSHSetup.swift:85` (`status()`
  checks only that both files exist); `apps/Aviary/Features/Settings/SettingsPage.swift`
  (executable from `Bundle.main.bundleURL`); `cli/aviary/Run/SSHConfigCommand.swift:33`
  (resolved real path).
- Problem: `ProxyCommand` holds the absolute path inside the app bundle. After the app is
  moved or renamed, Desktop fails with "command not found" and Settings still shows on, so
  the person is not offered Repair.
- Fix: `status()` compares `~/.aviary/ssh/config` with the block the current app would write
  and returns damaged (or "stale") when they differ; the app rewrites our own file (not
  `~/.ssh/config`) at launch when it is enabled and stale.

### 9. The Host block does not turn off forwarding on the client side

- Where: `shared/AviaryKit/Sources/AviaryKit/Desktop/SSHHostBlock.swift:37-46`.
- Problem: Desktop turns forwarding off itself, but the person can also run `ssh aviary` or
  `sftp aviary`. A common `Host *` with `ForwardAgent yes` then applies, and only the VM's
  sshd refuses it. With root in the VM (stage R, on the person's approval) the server is not
  trusted, and the person's ssh-agent keys would be usable from the VM.
- Fix: add `ForwardAgent no`, `ForwardX11 no`, `ClearAllForwardings yes`,
  `PermitLocalCommand no` and `IdentityAgent none` to the block. The Include is at the top,
  so these values win.

### 10. The key pair can be made twice at the same time

- Where: `daemon/aviaryd/Runs/SSHKeyPair.swift:35-48`;
  `daemon/aviaryd/Daemon/Service/LiveServeServices.swift:574` and `:721`.
- Problem: `publicKey()` runs in the coordinator and `privateKeyPathMakingPair()` from XPC,
  outside the actor, on one shared value with no lock. On first use both can see a missing
  pair, remove and run `ssh-keygen`; a run can get a public key whose private key was then
  replaced, and its gate refuses the login.
- Fix: a lock (Mutex) around the check-and-make in `SSHKeyPair`; a test with two concurrent
  calls.

### 11. Scenario checks that do not test what they say, and missing negative checks

- Where: `tests/integration/runner/RunDesktopSshScenario.swift:183` (D9-10), `:140-150`
  (D9-6, D9-7), `:186-190` (D9-11).
- Problems:
  - D9-10 "a password login is refused": the shared `ssh()` sets `BatchMode=yes`, which
    stops the client from sending any password. It passes even if the server accepted
    passwords.
  - D9-6 and D9-7 poll for 40 s. A repo that exists at start must be read-only at once
    (before the agent starts); the poll hides a missing first pass.
  - D9-11 checks only the daemon's TCP listeners, not the guest's.
  - Missing, though the plan's D9 or section 6 asks for them: a dot folder of the home is
    not visible; `ssh -L`, `-R`, `-W` and `-A` are refused; no listening TCP socket in the
    guest (`ss -ltn`); a repo created after start is read-only within one scan; the scrub
    empties a token written over SSH.
- Fix: drop `BatchMode` for D9-10 and use `SSH_ASKPASS` with a fixed wrong password and
  `-o NumberOfPasswordPrompts=1`, or check `sshd -T` output in the guest; check D9-6/7 once,
  without a poll; add the missing checks.

## Notes

12. sshd hardening (`guest/linux/internal/sshgate/sshgate.go:98-117`): add
    `DisableForwarding yes`, `PermitListen none`, `PermitOpen none`,
    `AuthenticationMethods publickey`, and `ClientAliveInterval 60` with
    `ClientAliveCountMax 3`, so a dead client does not keep the run awake forever; prefix the
    authorized key with `restrict,pty`.
13. Four connections per run (`RunCoordinator.maxSSHConnections`, `sshgate.MaxConnections`).
    The docs say Desktop logs in at least twice per connection; two or three Desktop sessions
    may hit `capacity`. Check with the owner.
14. `scripts/clean-reinstall.sh` rewrites `~/.ssh/config` with `cat >` (not atomic, follows a
    symlink, `-O` tests the target only) and leaves a backup copy beside it. Use a temp file in
    the target's folder and `mv`, as `DesktopSSHSetup` does.
15. The scan matches names exactly (`protectscan.go` `names[c]`), so `.GIT` repositories and
    `.Claude` folders are never found (the C90 case limit); depth 6 and the 2,000-entry cap
    stop silently; entries skipped for a link are never shown to the person.
16. `noSavedState` means Desktop installs its remote side (337 MB in SD-1, up to 1 GB per the
    docs) again at every new Desktop run, that is after each 30 minutes idle. Consider a cache.
17. The disable message ("ends when its last connection closes") is wrong: it ends 30 minutes
    later (`ClaudeDesktopModel.disable`). Turning off does not stop a running Desktop run.
18. The Desktop run registers its first root (for example `~/Applications` or `~/Desktop`) as
    an Aviary project, and that project's allowed paths remove protection in every root.
19. `SSHRelay.pump` closes both directions at the first end of file, so the half-close that
    `SSHPump` keeps on the CLI side is lost. Harmless for SSH; the comments disagree.
20. The scrub leaves `clientSecret` of dynamically registered MCP clients.
21. Not yet done: amendment C92, the owner test plan section, the handover; the scenario is
    uncommitted and no log shows it passed. The run list finds the Desktop run by its title
    "Claude Desktop", which a rename would break.

## Check of the fixes

Checked 18 December 2026 against commits 10d31d2, 3de7a26, 9e315b2, 4da2aac, 52337a9,
f2bd088, ae83c45, c453d68, 2bbb6bb and 4d58889. Only the findings above and the new code were
checked, by reading. Nothing was run.

Summary: 7 fixed, 4 partly fixed, 0 not fixed (blockers and should-fix); 2 new faults, both
small.

| # | Result | Evidence or what is left |
|---|--------|--------------------------|
| 1 | Fixed | Ruling 9.3; `DirectLiveRecord.swift` (FSEvents over all roots, capped at 200,000 paths); `FinalCheckpointsDirectRoots.swift` (list marked no undo, protected names compared with case folded); `RunCoordinator` starts and ends the record; confirm sheet states no undo and the C90 sentence. Limit: the record also lists the person's own Mac edits under the roots. |
| 2 | Partly fixed | `protectscan.go:160-176`: one budget per root, package folders and `.Trash` skipped, incomplete roots logged. Left: "INCOMPLETE" goes only to the guest log (nothing in daemon or app reads it), and the run still starts. Fix: send the incomplete roots to the host and show them in Settings or as a run note. |
| 3 | Partly fixed | Each root opened once per start, kept for the run (`DesktopRun.open`, `desktopPreopened`), skipped roots kept with reasons. Left: `desktopSkippedRoots()` (`RunCoordinator.swift:4081`) is not served over XPC or shown in the app, and `desktopRoots()` (`:4065-4078`) still runs the full `ShareRoot` scan of every root on each Settings refresh and drops refused roots without a reason. Fix: add the skipped list to `DesktopRootsReply`; list without the scan in `desktopRoots()`. |
| 4 | Fixed | `DesktopRun.swift` `excludedNames`, compared with case folded. New text fault: `ClaudeDesktopSection.swift:138` still says "except Library and bin". |
| 5 | Fixed | `overlapConflict` names the Desktop run; Desktop leaves out a held root; `ensureDesktopRun` waits for `desktopStopping`, set in the same actor step that clears `desktopRunID`. Tests in `DesktopRunConflictTests.swift`. |
| 6 | Fixed | `run.go`: scrub when `m.SSH != nil`; inotify on `~/.claude` (`mcpwatch_linux.go`); 1 MB read limit. Notes: a watch on a `~/.claude` that is removed and made again goes dead (fallback every 30 s); the "readable for a moment" limit is not stated in Settings or an amendment (C92 is still missing). |
| 7 | Fixed | `protect.go` `forget` and `protectscan.go` `dropGone`: binds missing from mountinfo are dropped from `bound`, `active` and `seen`, so they are protected again. Not checked in a VM. |
| 8 | Fixed | `DesktopSSHSetup.status()` returns damaged when the ProxyCommand program is missing or not executable; Repair rewrites it. An old copy left at the old path still reads as enabled. |
| 9 | Fixed | `SSHHostBlock`: ForwardAgent, ForwardX11, ClearAllForwardings, PermitLocalCommand, IdentityAgent none. |
| 10 | Fixed | `SSHKeyPair` static `NSLock` around check-and-make. |
| 11 | Partly fixed | D9-10 now needs "Permission denied (publickey" (the server's list of methods), which proves the point. Left: D9-6/7 still `poll(40)`; still no checks for `ssh -L/-R/-W/-A` refused, no guest TCP listener, a home dot folder not visible, a repo made after start, the scrub. |
| 12 | Fixed | `sshgate.go`: DisableForwarding, PermitListen/PermitOpen none, AuthenticationMethods publickey, ClientAlive 60x3; `restrict,pty` key. |
| 14 | Fixed | `clean-reinstall.sh`: temp file plus `mv`, mode kept, symlink left alone (silently: no line says so). |
| 19 | Fixed | `SSHRelay` half-close (4d58889). |
| 13, 15, 16, 18, 20 | Open (notes) | Not changed: 4 connections, exact-case scan names, reinstall on each Desktop run, project allowed paths over all roots, `clientSecret`. |
| 17 | Open (note) | `ClaudeDesktopModel.swift:180` still says the run ends when its last connection closes. |
| 21 | Partly | Scenario committed (ae83c45). C92 and the owner test plan section are still missing. |

New faults from the fixes:

- N-a (note) `Runs/SSHSlotConnection.swift:28` and `Telemetry/ShellRelay.swift:429`: the
  wrappers always say they can half-close, and `closeWrite()` does nothing when the inner
  connection cannot. `SSHRelay.pumpUp` then neither half-closes nor closes, which goes against
  its comment ("closed whole"). Today the inner connection is a `FileDescriptorConnection`, so
  this does not happen. Fix: close the inner connection whole in that case.
- N-b (note) The guest does not keep a half-close. `endWatch` cancels sshd at the first end of
  file (`sshgate.go`, `endWatch.Read`), so the relay's half-close ends the session in the
  guest anyway. Harmless for OpenSSH clients; make the comments agree or drop `endWatch`'s
  cancel now that `ExecRunner` closes on sshd's exit.
- The text in item 4 above.

c453d68 (nologin wait, 90 s limit under ConnectTimeout 120) and 2bbb6bb (own pipes, Wait
returns when sshd exits, output drained for at most 2 s) look correct; no new fault found.
