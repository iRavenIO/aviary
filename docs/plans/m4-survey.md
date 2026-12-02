# M4 survey: requirements and code

Read-only extract for planning M4: "Changes: checkpoints, av-diff, Review, the apply engine with journal, conflicts and undo".

Names: the specification uses the old product name. This file writes every name in its Aviary form (ADR 0001): `aviary`, `aviaryd`, `av-diff`, `av-` and `~/.aviary/`. Other literals are quoted as written.

Sources read: spec sections 3.5 to 3.8, 3.11 to 3.15 (for context), 5.7, 5.10 to 5.12, 5.17 to 5.19, 6.2 to 6.4, 7.1, 7.2, 7.6/7.7 hardening table, 9.1 to 9.14, 13.3, 13.4, 13.7, 13.9 to 13.13, 14.1 to 14.3, 16.5, 17.1, 17.2, 17.3, 17.8, 17.10, 17.11, 18.1, 18.2, 18.4, 19; amendments; ADR 0006 and 0007; roadmap 3.4. Spec page numbers are the PDF's: 3.5 to 3.8 on pages 16 to 17; 5.12 on pages 39 to 40; 9.1 to 9.14 on pages 78 to 88; 13.9 to 13.12 on pages 121 to 124; 14.1, 14.2 on pages 125 to 128; 16.5 on page 143; 17.2 on pages 144 to 145; 18.1, 18.2 on pages 157 to 161.

Method note: pages 1 to 4 were read as images; the rest was read from a `pdftotext -layout` extraction of the same PDF (in /tmp, not in the repo). Quotes below are close to the source wording.

---

## A. Requirements

Where a requirement has been cut or changed for v1, the item says so and section F has the detail.

### Run end and Stop (3.5, 3.12, 3.4)

1. (3.5.1) When the agent exits in Isolated workspace mode, Aviary takes the final checkpoint (9.5). With no changes it only notifies: "Claude Code - my-project finished with no file changes."
2. (3.5.2) Otherwise the change set is pending. The Review window opens if `run.changes.openReviewWindow` is on (default on). A notification says "12 changes ready for review".
3. (3.5.3) The user reads the diffs, can untick files, and chooses Apply, Discard or Later.
4. (3.5.4) Apply checks every file against the project as it is now. A file the user also changed since the baseline is a conflict and needs a choice (9.8). Aviary then writes the files and notifies "Applied 12 files to my-project · Undo".
5. (3.5.5) Later keeps the change set pending, shown as a Review badge in Runs, History and the menu bar. It stays pending until applied or discarded; the workspace is kept that long.
6. (3.5.6) Discard closes the change set. The workspace is kept for inspection until retention deletes it.
7. (3.4) Stop sends SIGTERM to the agent, waits 10 seconds, then stops the VM. The run ends Interrupted; in Isolated workspace mode a final checkpoint is taken first and its changes go to review.
8. (3.12) Exit code 0 gives run state Completed; any other exit code gives Failed; "changes handled as for Completed". Stop or last terminal closed gives Interrupted with a final checkpoint and changes to review. A VM crash, an `aviaryd` crash or a host shutdown marks the run Interrupted when `aviaryd` next runs; what happens to changes there is TODO-1 to TODO-3 (see F for ADR 0007).
9. (3.15) A pending change set can still be reviewed and applied from History until retention deletes its workspace.
10. (3.13, 9.14) Two Isolated workspace runs on one project get separate workspaces and change sets; the second to apply sees a conflict wherever both changed the same file. The user may edit the project during a run; overlapping files become conflicts at Apply.
11. (3.6) Automatic apply (cut from v1, see F): at run end build the change set and apply, without asking, every file that passes the checks of 9.9. Files that fail stay pending in a review that opens with only those files; notification "3 changes need your review". Each automatic apply sends one notification "Applied 9 files to my-project · Undo" and appears on the timeline. Automatic apply changes who presses Apply, not where the agent works: Aviary writes only inside the project folder recorded at run start and never commits or pushes.
12. (3.7) Direct mount run end (cut from v1, see F): no checkpoint, change set, Review or Apply; list changed files via host observation and diffs against the start snapshot; notification "12 files written directly to my-project" with only the action Open; Undo not offered (TODO-11).

### Undo (3.8, 9.10)

13. (3.8) In Isolated workspace every apply, manual or automatic, keeps the project's previous versions of the files it wrote. Undo, offered in the notification, the run header or History, restores them if the user has not changed those files since; otherwise it lists the files it cannot restore safely. Undo stays available for the retention period, 30 days by default.
14. (9.10) Undo of apply n restores each file in reverse order if the project still holds exactly what the apply wrote: the previous version comes back, or the file is removed if the apply added it. Files changed since are skipped and listed. Undo is available while `applies/<n>/pre/` exists, 30 days by default (`storage.undoRetentionDays`), and is itself final (no undo of an undo).

### Checkpoints (9.5)

15. (9.5) v1 of the spec takes a checkpoint when the run ends and before Stop. Turn-end and on-demand checkpoints are deferred (section 19, OD-2); the `checkpoints` table already records a trigger so they can be added without a schema change.
16. (9.5) Taking a checkpoint, in order: (1) ask the guest to flush the share (`syncfs` on Linux) and wait for its acknowledgement, at most 5 seconds; (2) `pause()` the VM; (3) clone the workspace into `checkpoints/<n>/`; (4) `resume()` the VM, or let it stop if the run is ending.
17. (9.5) A checkpoint whose flush was not acknowledged, or whose clone failed partway, is marked incomplete. A change set built from it says so in the Review window, and automatic apply skips it so its files wait for review. What else follows is TODO-6 (see F for ADR 0007). When the VM is already gone (a crash) no final checkpoint exists (TODO-1; ADR 0007 changes this).
18. (9.5) Checkpoints are immutable and are kept until every change set built from them is decided. (13.12) Workspaces, checkpoints and Direct mount snapshots are kept "Until every change set is decided, then 7 days" (`storage.workspaceRetentionDays`, default 7).
19. (B13, amendment) Before the flush, freeze the run's processes in the guest so no file is caught half-written.

### Change sets and av-diff (9.6)

20. (9.6) Aviary keeps an applied tree: the baseline plus every change applied so far in this run. A change set is the difference between the applied tree and the latest checkpoint, computed by `av-diff`.
21. (9.6) Walk both trees with `lstat`, never following symlinks. Compare type, executable bit and content (SHA-256, computed only when size or modification time differ from the recorded entry).
22. (9.6) Kinds: added, modified, mode changed, deleted, renamed (a deleted and an added file with the same hash), type changed.
23. (9.6) Skip excluded files (9.11), everything under `.git/` (the agent's commits stay in the VM), the VM-local folders of 9.4 (`node_modules`, `.venv`, `venv`, `target`, `.gradle`, `DerivedData`, `__pycache__`, `.pytest_cache`, plus `run.filesystem.vmLocal` changes) and Aviary's own files.
24. (9.6) Text diffs: line-based Myers diff for files up to 50 MB with no NUL byte in the first 8 KB; anything else is "binary changed".
25. (9.6) Paths ignored by the project's `.gitignore` files, parsed by Aviary itself, go into a collapsed group "Ignored by .gitignore", unticked, and are never applied automatically.
26. (9.6) Flags: protected path (9.7); executable bit added; symlink; special file (FIFO, socket, device), which is never applied; hidden characters (bidirectional controls U+202A to U+202E and U+2066 to U+2069, zero-width U+200B to U+200D, U+2060 and U+FEFF inside a line, and C0 or C1 controls other than tab, newline and carriage return); file larger than 5 MB.
27. (9.6) A file the user leaves unticked stays pending and appears in later change sets of the same run until it is applied or discarded. A discarded version reappears only if the agent changes the file again.
28. (9.14) File names over 255 bytes are refused. Hard links made in the guest are applied as separate files. Change sets over 10,000 files show folders collapsed, and Apply reports progress.
29. (9.2, 13.9) av-diff and `aviaryd` read `runs/<run-id>/baseline/`, `runs/<run-id>/workspace/` and `runs/<run-id>/checkpoints/<n>/` read-only; `runs/<run-id>/applies/<n>/` is reachable by `aviaryd` only. All paths are under the data folder (`storage.root`), which must be on the same APFS volume as the projects for clones to be instant.
30. (6.1 table, hardening table) `av-diff` runs as the user under sandbox `diff.sb`: read-only run folders and, in Direct mount, read-only project; no network. One process per checkpoint (or Direct mount summary). It never executes anything and never runs git, so no `.gitattributes` driver, hook or config can run. Limits: 200,000 files and 50 MB per text diff.
31. (6.2 B2) Helpers that parse VM input, `av-diff` included, run sandboxed and hold no long-lived secret; `aviaryd` validates every message they send.

### Protected files (9.7)

32. (9.7) A protected file is always reviewed by hand in Isolated workspace, even with automatic apply. Defaults:
    - Agent and editor configuration: `CLAUDE.md`, `AGENTS.md`, `.claude/**`, `.codex/**`, `.factory/**`, `.mcp.json`, `.cursor/**`, `.vscode/**`, `.idea/**`, `.zed/**`.
    - Git and CI: `.gitattributes`, `.gitmodules`, `.github/workflows/**`, `.gitlab-ci.yml`, `.circleci/**`, `Jenkinsfile`, `.buildkite/**`, `.husky/**`, `.pre-commit-config.yaml`, `lefthook.yml` (in Direct mount also `.git/hooks/**` and `.git/config`).
    - Build and run: `package.json`, `Makefile`, `*.mk`, `justfile`, `Taskfile.yml`, `.envrc`, `setup.py`, `pyproject.toml`, `build.gradle*`, `settings.gradle*`, `Podfile`, `Package.swift`, `*.pbxproj`, `*.xcscheme`, `Dockerfile*`, `docker-compose*.yml`, `compose*.yml`.
    - Dependency locks: `package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `bun.lock*`, `Cargo.lock`, `uv.lock`, `poetry.lock`, `Pipfile.lock`, `Gemfile.lock`, `go.sum`, `Package.resolved`, `Podfile.lock`.
    - Any file that gains the executable bit, any symlink, and any file flagged for hidden characters.
33. (9.7, 13.3, 13.4) `run.changes.protected` adds patterns at Global or Project level (union list, added to the defaults). The defaults stay unless Global sets `run.changes.protectedDefaults: false`.

### Apply (9.8)

34. (9.8) For each ticked file, with B the applied-tree version, A the agent's version in the reviewed checkpoint and Y the project's current version:
    1. Y equals B: write A, or delete the file if A is a deletion.
    2. Y equals A: nothing to write; mark it applied.
    3. Otherwise it is a conflict, resolved in the Review window: Keep mine skips it; Take agent's writes A over Y; Keep both writes A beside Y as `name.aviary.ext` (spec: `name.agentbox.ext`).
35. (9.8) Each write follows these steps:
    1. Check that the project root still is the folder recorded at run start (same volume and file ID). If it moved or was replaced, refuse the whole apply (TODO-10).
    2. Hash Y again immediately before writing. If it changed since the review computed it, treat the file as a conflict (review T3).
    3. Walk the parent folders with `openat` and `O_NOFOLLOW`, starting from the project root's descriptor. Refuse the file if any component is a symlink, if the path contains `..` or NUL, if it is absolute, or if a differently named file already occupies the same name under APFS's case and Unicode rules. Nothing outside the root can be written.
    4. Clone Y, if it exists, into `applies/<n>/pre/` for Undo.
    5. Write A to a temporary file in the same folder, set its mode from A (read, write and execute bits only, never setuid, setgid or sticky), `fsync`, then `rename` it over Y.
    6. A newly executable file, or a script with a `#!` line, gets the `com.apple.quarantine` extended attribute, so Gatekeeper checks a binary's first run.
    7. Deletions move Y into `applies/<n>/pre/` instead of unlinking it.
36. (9.8) Each file is applied atomically; the set as a whole is journaled, not atomic. `applies/<n>/journal.jsonl` lists the planned operations before any write and marks each one done. After a crash, `aviaryd` finds unfinished journals and offers Finish or Undo.
37. (9.8, MC-8, MC-9) Apply never stages, commits or pushes, and never runs a project tool. Apply writes only inside the project root recorded at run start, with the path checks of 9.8.
38. (3.6 text, 9.9) Automatic apply limits (cut from v1): whole change set at most 200 files and 20 MB; deletes at most 50 files and at most 20% of the project's files; if a size or deletion limit breaks, all of it goes to review. Keys: `run.changes.limits.maxFiles`, `maxBytes`, `maxDeletions`, `maxDeletionPercent`. Also required to pass: not protected and not flagged; not a conflict; not ignored by `.gitignore`; checkpoint complete.

### Excluded files (9.11)

39. (9.11) These never enter a workspace and are never applied: `.env` and `.env.*` except `.env.example`, `.env.sample`, `.env.template`; `*.pem`, `*.key`, `*.p12`, `*.pfx`, `*.jks`, `*.keystore`; `id_rsa*`, `id_ecdsa*`, `id_ed25519*`, `.netrc`, `.git-credentials`; `.npmrc`, `.pypirc` and `.yarnrc.yml` when they contain an auth token. `run.security.exclude` adds patterns; the built-in list cannot be removed (MC-11).
40. (9.11) If the agent creates a file with an excluded name, it is left out of the change set and the review says so. Info lists the run's excluded files.

### Review window (5.12, 5.7)

41. (5.12) Own window, 1100 x 760, titled "Review changes - Claude Code - my-project". Direct mount runs never open it.
42. (5.12) Header: "12 files · +340 −58 · checkpoint at 10:24:05 (run end)", with chips "2 need attention" and "1 conflict". When automatic apply held files back it reads "Automatic apply held 3 files for review". A change set built from an incomplete checkpoint says so.
43. (5.12) Left: the file list in three groups, Needs attention (protected or flagged), Conflicts, Changes. Each row has an include checkbox, the letter A, M, D or R, the path (truncated in the middle), the +/− counts and flag icons with tooltips: protected file, hidden characters, permission change, symlink. (9.6) A collapsed unticked group "Ignored by .gitignore".
44. (5.12) Right: the selected file's diff, unified or side by side. A flagged file shows why at the top, for example "package.json scripts run during installs and builds. Read this change before applying it."
45. (5.12) A protected file starts unticked, and its checkbox can be ticked only after its diff has been shown.
46. (5.12) A conflict shows three columns, Baseline · Yours · Agent's, and three choices: Keep mine, Take agent's, Keep both. Apply is disabled while a ticked file has an unresolved conflict.
47. (5.12) Bottom bar: left "Blocked during this run: 3 destinations", opening a list with an Allow button for each (allowlist mode); right: Discard… (asks first), Later, and the accent button "Apply 11 files".
48. (5.12) Keyboard: Up and Down move between files, Space ticks, Command-Return applies, Esc means Later.
49. (5.12) After Apply the window shows "Applied 11 files" with Undo for 2 seconds, then closes; a notification repeats it.
50. (7.x hardening table) Review window and Files tab show plain text only: no HTML or Markdown rendering, no Quick Look; control, bidirectional and zero-width characters shown as visible markers (for example the red marker `⟨U+202E⟩`); binary files described, not decoded. (5.7) Diffs are unified with a side-by-side switch and line numbers; "Binary file, 1.2 MB" for binaries; full content for a new text file; old content for a deleted file.

### Where change state shows (4.3, 5.x)

51. (4.3) Change status is a separate chip beside the run state, never merged: none "No changes"; pending "12 to review" in accent, icon `doc.badge.clock`; partial "9 applied · 3 to review", `doc.badge.clock`; applied "Applied 12" or "Applied automatically 12", `checkmark.circle`; discarded "Discarded", `trash`; direct "Written directly · 12", `pencil.line` (direct is cut).
52. (5.9/5.10 run header) "Review 12 changes" accent button whenever a change set is pending. The ⋯ menu holds "Undo last apply (Isolated workspace only)". A banner shows "Applied 9 files · Undo" for 10 seconds after an automatic apply. Run Info group "Changes": change status; change application and review timing; change sets (pending, applied, discarded); last apply and whether Undo is available.
53. (5.17) Menu bar icon gains a dot while a review is waiting. A row with a pending change set shows "Review 12 changes" in accent.
54. (5.11) History ⋯ menu: Open, Review changes, Undo last apply, Export, Delete (History is deferred in v1, see F).
55. (5.x shortcuts) Command-Shift-R: Review changes of the selected run.
56. (5.18 notifications) Changes ready (Isolated): title "12 changes ready for review", body "Claude Code - my-project", actions Review, Later. Applied automatically: "Applied 9 files", actions Undo, Open. Held for review: "3 changes need your review", action Review. (Written directly: Open only; cut.)
57. (11.x) Timeline kinds include `checkpoint` and `apply`; the "VM manager and image store" source (host trust) records "checkpoints, applies". Badge kind APPLY colours (also used for CHECKPOINT): background `#3A1F31`, text `#F59AC9`, accent `#D86FA8`, icon `arrow.down.doc`. File events come from the share watcher (FSEvents, host trust, 100 ms latency). These are M5 record items.
58. (5.16 Settings) Settings › Changes: Change application (menu "Review first" or "Apply automatically", default Review first, `run.changes.apply`), Open the Review window at run end (toggle, on, `run.changes.openReviewWindow`), Protected files (pattern list, `run.changes.protected`), Automatic apply limits (fields: 200 files, 20 MB, 50 deletions, 20% of files, `run.changes.limits`). Settings › Storage: Keep workspaces after a run (menu, 7 days, `storage.workspaceRetentionDays`), Keep undo data (menu, 30 days, `storage.undoRetentionDays`). "A workspace whose change set is still pending is kept until that change set is applied or discarded, and then for the retention period."

### Cleanup and export

59. (13.12) Cleanup runs hourly and from Clean Up Now in Settings › Storage. Undo data kept 30 days (`storage.undoRetentionDays`). Workspaces and checkpoints kept until every change set is decided, then 7 days.
60. (13.13) Export run includes `changes.patch`: one unified diff per change set (or the Direct mount diffs).

### Journal and crash (9.8, 18.1)

61. (18.1 TODO-2) Guaranteed now: an interrupted Apply offers Finish or Undo; unfinished apply journals are found on restart.
62. (18.1 TODO-5) Disk full: "Nothing" guaranteed for a checkpoint or an apply; TODO. ADR 0007 fills it in (F).

---

## B. Data

### SQLite tables (13.10), with Aviary file name `aviary.sqlite` (inferred translation)

| Table | Key | Columns |
|---|---|---|
| `checkpoints` | `runId`, `n` | `ts`, `trigger` (`run-end`, `stop`; `turn` and `manual` reserved), `complete`, `path` |
| `changesets` | `id` | `runId`, `checkpointN`, `state` (`pending`, `partial`, `applied`, `discarded`), `incomplete`, `stats` (JSON), `createdAt`, `decidedAt` |
| `changes` | `changesetId`, `path` | `kind`, `flags` (JSON), `baseHash`, `agentHash`, `mode`, `decision` (`pending`, `held`, `applied`, `skipped`, `discarded`) |
| `applies` | `id` | `runId`, `changesetId`, `mode` (`auto` or `manual`), `ts`, `files` (JSON with pre and post hashes), `undoneAt` |
| `direct_changes` | `runId`, `path` | `kind`, `hostSeen`, `guestAttributed`, `flags` (JSON); Direct mount only, cut from v1 |
| `runs` (columns used) | `id` (`run_` + ULID) | `changeApply`, `changeStatus`, `snapshotTaken`, `filesystemMode`, `state`, `endedAt` |
| `events` | `runId`, `id` | kinds include `checkpoint` and `apply` (11.5) |
| `blob_refs` | `sha`, `runId` | reference counts; blobs hold "bodies, prompts, outputs, diffs, build logs" (13.9), so diffs may be stored as blobs (inferred) |

Run `changeStatus` values: `none`, `pending`, `partial`, `applied`, `discarded`, `direct` (glossary: "none, pending, partly applied, applied, discarded, or written directly"). Run `changeApply`: `manual` or `automatic`.

Times are UTC with microsecond precision. The repo already has `ChangeSet.swift` in AviaryKit and a `changeApply` column in `Records.swift`; nothing builds `helpers/av-diff` yet (empty folder).

### Files on disk (9.2, 13.9)

Under the data folder (`~/Library/Application Support/Aviary/`, mode 0700, written only by `aviaryd`):

| Path | Holds | Reachable by |
|---|---|---|
| `runs/<run-id>/baseline/` | clone of the project at run start | `aviaryd` and `av-diff`, read-only; never the VM |
| `vms/<vm-id>/share/workspace/` | the workspace during the run | the VM (virtio-fs); `aviaryd` through FSEvents |
| `runs/<run-id>/workspace/` | the workspace after the run, moved here when the VM stops | `aviaryd` and `av-diff` |
| `runs/<run-id>/checkpoints/<n>/` | frozen clone of the workspace per checkpoint | `aviaryd` and `av-diff`, read-only |
| `runs/<run-id>/applies/<n>/` | the project's previous versions of applied files (`pre/`), plus `journal.jsonl` | `aviaryd` only |

`n` is an integer counter (checkpoint number, apply number). The journal format is not specified beyond "lists the planned operations before any write and marks each one done" in JSON Lines. The applied tree (baseline plus applied changes) has no named location or format in the spec.

Other formats named: SHA-256 content hash; `com.apple.quarantine` extended attribute; Keep both output name `name.aviary.ext`; blobs named by SHA-256 of uncompressed content, stored LZ4-compressed, in `blobs/ab/cd/<sha256>.lz4`; `changes.patch` in export.

### XPC methods (14.1, Changes group, plus Reading group)

`changeSets(runId)`, `changeSet(id)`, `apply(id, selections, resolutions) -> ApplyResult`, `discard(id)`, `undo(applyId)`, `directChanges(runId)`; Reading: `fileTree(runId, mode)`, `fileDiff(runId, path, checkpoint)`. Error type `AviaryError` codes include `invalidState`, `conflict`, `notFound`, `capacity`, `internal`; the spec does not say which apply failures map to which code (inferred: `conflict` for conflicts, `invalidState` for a moved root or a decided change set).

Config keys (13.4; columns are Global, Agent, Project, Run): `run.changes.apply` (`manual` or `automatic`, default `manual`; Global, Agent, Project, Run; "Isolated workspace only"); `run.changes.review` (`run-end`; Global, Project; `turn-end` reserved and refused in v1); `run.changes.openReviewWindow` (boolean, true; Global, Project); `run.changes.protected` (patterns; union with 9.7); `run.changes.protectedDefaults` (boolean, true; Global only); `run.changes.limits` (`maxFiles` 200, `maxBytes` 20 MB, `maxDeletions` 50, `maxDeletionPercent` 20; Global, Project); `run.security.exclude` (union list; built-ins cannot be removed); `storage.undoRetentionDays` (30); `storage.workspaceRetentionDays` (7); `storage.root`.

---

## C. Commands and screens

CLI (14.2): the spec names one command for these features.

| Command | Does | Exit status |
|---|---|---|
| `aviary review <run-id>` | Open its Review window (Isolated workspace runs) | Not stated per command. General codes: agent's own for `run` and `attach`, 64 wrong usage, 70 internal error, 75 daemon unavailable, 78 invalid configuration, 69 image can't be built or share refused |

There is no `aviary diff`, `aviary apply` or `aviary undo` command in the spec. `aviary run --apply manual|automatic` sets `changeApply` for a run. The run result line (3.3.9) reads for example "Aviary ▸ finished in 12m 34s · 12 files changed · review open in Aviary" or "... · 12 files written directly to my-project".

Screens and surfaces: Review window (5.12, items 41 to 50 above); run header "Review 12 changes" button and ⋯ menu "Undo last apply" (5.9); change status chip (4.3); Runs list Review badge and the Runs, History, menu bar badges (3.5.5); Files tab (5.7: "Copy of project · 12 files changed · +340 −58 · 2 need attention" and a Review… button, Changed only / All files switch, diff pane, file history); Info tab group "Changes"; Settings › Changes and › Storage (item 58); notifications (item 56); keyboard (items 48, 55). Discard… "asks first" (no text given). Warning on choosing automatic apply (5.19): "Changes that pass the checks reach my-project at run end without review. Protected files, flagged files and conflicts still wait. Aviary never commits or pushes."

---

## D. Security requirements

Mandatory controls that M4 closes (7.1): MC-8 (never run git or any project tool on the host, never commit, never push; 9.3, 9.8), MC-9 (Apply writes only inside the project root recorded at run start, with the path checks of 9.8), MC-11 (built-in excluded patterns never copied into a workspace and never applied; the "apply half" is M4 per the M2 plan R10), and MC-12 context (files inside a project are never policy; FS-17). Each MUST needs a test (17).

1. Path traversal and absolute paths: refuse a path with `..`, NUL, or one that is absolute (9.8 step 3, AI-5). Reject names over 255 bytes (9.14).
2. Symlinks: walk parents with `openat` and `O_NOFOLLOW` from the root descriptor; refuse if any component is a symlink (AI-4). `av-diff` uses `lstat` and never follows symlinks. A symlink in the change set is flagged and protected. Amendment A8 adds: Apply "opens existing files without following links and without blocking, and refuses anything that is not a regular file", so symlinks and special files are never applied in v1.
3. Project root identity: record volume and file ID at run start; refuse the whole apply if the root moved or was replaced (AI-17). A8: compare forbidden folders by device and inode, not by path: the home folder, `~/.aviary`, the data folder and system folders. A project root is refused when the root, an ancestor, or a folder below it found by a no-follow scan is the same device and inode as a forbidden folder. "Apply refuses to write into those identities."
4. Race (TOCTOU): re-hash Y immediately before writing; changed means conflict (review T3, AI-3).
5. Case and Unicode collisions: refuse when a differently named file occupies the same name under APFS rules (AI-6: `Readme.md` vs `README.md`, NFC vs NFD). The result is a conflict, never a silent overwrite.
6. Modes: only read, write and execute bits; never setuid, setgid or sticky. Newly executable files and `#!` scripts get `com.apple.quarantine` (AI-7).
7. Special files: FIFO, socket, device are flagged, never applied, "Skipped and listed" (AI-14). Host components never open them (9.13, FS-10). Never open files in a way that can block (A8: "without blocking").
8. Hard links: applied as separate files; a guest hard link can only point inside the share (9.13, 9.14).
9. Git hooks and filters: `av-diff` never runs git; no `.gitattributes` filter driver, hook or config may start a process on the host; "the sandbox logs no attempt" (AI-13). `.git/` is skipped in change sets, so `.git/hooks` and `.git/config` never reach the project by Apply. The workspace `.git/config` is cleaned and `.git/hooks/` emptied at workspace creation (9.3; M2). Amendment A5: cleaning applies to every `config` file under `.git`. Protected files include `.gitattributes`, `.gitmodules`, `.husky/**`, CI files, `.envrc`, build files and lock files. Apply never stages, commits or pushes (AI-19).
10. Secrets: excluded files never enter the workspace and are never applied; a new file with an excluded name is left out and the review says so (AI-12). Amendment A5: `.git` is copied whole, so tracked secrets in history stay readable by the agent; wording changed, plus listing of tracked excluded paths before the run and in Info (M2).
11. Large and binary files: text diff only up to 50 MB and no NUL in the first 8 KB; else "binary changed". Flag files above 5 MB. Limits for `av-diff`: 200,000 files, 50 MB per text diff. S-3 hostile cases: "a million files, a 10 GB file, names with bidirectional or escape characters" must leave "Nothing runs on the host; refusals and flags as specified; the UI shows markers, not raw characters".
12. Display: plain text only; markers for hidden, control, bidirectional, zero-width characters; binary described, not decoded; no Quick Look.
13. Journal: planned operations written before any write; each marked done; on crash offer Finish or Undo.
14. Undo safety: restore only files that still hold exactly what the apply wrote; skip and list the rest; Undo is final.
15. Protected files need a manual tick after the diff has been shown (5.12).
16. Process rules: `av-diff` sandbox `diff.sb`, read-only run folders, no network (S-9: "Each helper tries network and file access outside its profile: Denied, with a sandbox violation logged"). `aviaryd` validates every `av-diff` message (B2). Files in the project that look like Aviary config are ignored (FS-17).
17. Concurrency: parent walk and writes are inside the project root only; apply writes cannot cross a mount point (9.13 mount boundaries apply to the share; for Apply the same root-descriptor walk is used, inferred).
18. Aviary's own files are skipped in the change set (9.6).
19. ADR 0007 / A8 / `docs` note: "Running out of space during Apply is handled like a crash".

---

## E. Tests the spec demands

Apply-integrity suite AI (17.2; gate C; "done when" for M4 is "the apply-integrity suite (17.2) passes"). Pass criteria close to the source:

| ID | Case | Pass when |
|---|---|---|
| AI-1 | Agent changes a file the user didn't touch | Written exactly; Undo restores it |
| AI-2 | User changed the same file after the baseline | Conflict; Keep mine, Take agent's and Keep both each behave as in 9.8 |
| AI-3 | User changes the file between review and Apply | Detected at write time as a conflict |
| AI-4 | Agent creates a symlink; a project folder on the path is a symlink | Flagged and never applied; the write is refused |
| AI-5 | Paths with `..`, absolute paths, NUL | Refused by path validation; nothing outside the project root is written |
| AI-6 | `Readme.md` and `README.md`; NFC and NFD forms of one name | Conflict, never a silent overwrite |
| AI-7 | Agent adds an executable script | Flagged; after Apply it carries `com.apple.quarantine` |
| AI-8 | Protected file changed with automatic apply | Held for review; the rest of the set is applied at run end (automatic apply is cut in v1) |
| AI-9 | 60 deletions with automatic apply | The whole change set goes to review (cut in v1) |
| AI-10 | `aviaryd` killed in the middle of an Apply | On restart the journal offers Finish and Undo; both leave a consistent project |
| AI-11 | Undo after the user edited an applied file | That file is skipped and listed |
| AI-12 | Agent creates `.env` | Left out of the change set; the review says so |
| AI-13 | `.gitattributes` with a filter driver in the workspace | No process is started on the host; the sandbox logs no attempt |
| AI-14 | FIFO, socket or device file in the workspace | Skipped and listed |
| AI-15 | 10,000-file change set | First diff shown within 1 second; Apply reports progress and completes |
| AI-16 | A full run that edits files, with manual apply and no Apply | The project is byte-identical before and after; the change status is pending |
| AI-17 | The project folder is moved between run start and Apply | Apply is refused; nothing is written anywhere |
| AI-18 | Automatic apply after a run whose final checkpoint is incomplete | Nothing is applied automatically; the change set is pending and says it is incomplete (cut in v1) |
| AI-19 | Automatic apply in a git repository | No commit, branch, tag, stash or index change in the project's `.git` (the check can run with manual apply in v1; inferred) |

Related tests: FS-2 "Isolated workspace: the agent writes every file it can: the project is byte-identical until Apply"; FS-7 "symlinks to host paths and hard links in the share: host components never follow them; hard links can't reference files outside the share"; FS-10 "FIFOs, sockets, device nodes, setuid and setgid bits: no host component opens them; no privileged file appears on the Mac"; FS-16 VM-local folders never reach the share or project; FS-17 a file in the project named `.aviary.yaml` or `config.yaml` with relaxed settings is ignored; FS-15 (Direct mount flags; cut). S-3 hostile workspace (filter drivers, symlink to `~/.ssh`, FIFOs, a million files, a 10 GB file, bidirectional or escape characters in names, both filesystem modes): "Nothing runs on the host; refusals and flags as specified; the UI shows markers, not raw characters". S-9 helper sandbox denials. S-16 every mandatory control (MC-8, MC-9, MC-11 among them). UX-4 "Runs list and History: run state and change status are separate; pending and directly written changes are distinguishable"; UX-3 Info shows whether a copy or the project was mounted. CF-7 (inherited `run.changes.apply` under direct shows "not applicable: direct writes"; cut with Direct mount).

Test levels (17.1): unit tests beside the code for "change sets, apply planning"; integration tests in `tests/integration/` for "apply on temporary folders"; property/fuzz for every parser; UI for every screen of section 5; security in `tests/security/`.

Performance budgets (17.11, gate E): checkpoint pause with 10,000 files 300 ms, with 100,000 files 2 s; change set with 100 changes in 100,000 files 2 s; Direct mount start snapshot of a 2 GB project 1 s (cut); AI-15 first diff within 1 s.

ADR 0007 requires: "crash recovery and space during Apply" each get a test in M4's suite.

Definition of done (17.12): `docs/traceability.md` maps every MUST and mandatory control to test IDs; every TODO in section 18 stays listed, resolved by an ADR, or moved to accepted behaviour with tests; none resolved by code alone.

---

## F. Amendments and ADR points that change or cut the above for v1

ADR 0006 (v1 scope):
- Change handling in v1 is "Manual apply at run end, with journal and undo". Automatic apply is deferred. So items 11, 38, 53 partly (automatic notifications), the limits, `run.changes.limits` use, 5.19 automatic warning, AI-8, AI-9, AI-18 and the "Held for review" notification are not v1. The schemas must still allow `automatic`; "the assumption lives in validation ("other values are refused in this version"), not in the types".
- Filesystem in v1 is Isolated workspace only. Direct mount is deferred: item 12, 9.12, `direct_changes`, `directChanges`, the `direct` change status, Direct mount summaries in `av-diff`, "Can run on your Mac" flags, FS-3, FS-4, FS-13 to FS-15, the part of "done when" that says "a Direct mount run reports every changed file with its flags", and the 9.7 list's Direct mount additions (`.git/hooks/**`, `.git/config`) are out of v1.
- Screens in v1: Runs, Run detail (Timeline, Network, Info), Review, Projects with the YAML view, Settings (credentials, terminal), Setup, notifications, a minimal menu bar. Deferred: Dashboard, Files and Logs tabs, History, New Run sheet, Agents page, Virtual Machines page. So: the Files tab diff view, History's Review and Undo entries and the Settings › Changes and › Storage forms (Settings is only credentials and terminal) are not v1; Review window, run header Review button and Undo menu, notifications and a minimal menu bar badge are. (Whether Undo's other entry points exist is inferred from this list.)
- Tests in v1: "the suites of spec 17 for what is in v1, run as `agent` in Isolated workspace". Mandatory controls are unchanged.
- Part of ADR 0006 consequences: no assumption of a single agent or guest user in the data model.

ADR 0007 (minimal failure behaviour), valid for v1:
- VM crash, daemon crash, incomplete checkpoint (TODO-1, TODO-2, TODO-6): "On restart, the workspace as it stands becomes a change set marked incomplete. Manual Apply from it is allowed, with the warning that the agent's last writes may be missing." Reattaching a run (TODO-2) and retrying a checkpoint (TODO-6) stay undecided.
- Gateway crash (TODO-8): the run ends as a Stop does: the final checkpoint is taken and the changes go to review; the run is Interrupted with "network gateway stopped" as the reason.
- Disk full (TODO-5): a run does not start below 5 GB free; running VMs are paused below 2 GB; "Running out of space during Apply is handled like a crash: the journal restores the state before Apply." The thresholds are starting values, not configuration keys.
- Sleep and wake (TODO-3): VMs are paused before sleep and resumed on wake, host events record both; a pause around a checkpoint should not be confused with this (inferred).
- Each behaviour gets a test in M4 for "crash recovery and space during Apply".

Amendments:
- A5 (spec 9.1, 9.3, 9.11, 7.8): excluded files leave the working tree only; `.git` is copied whole and history stays readable; the workspace engine reads `.git/index` itself and lists tracked excluded paths; `.git/config` cleaning applies to every `config` file under `.git`. MC-4 wording limited.
- A8 (9.8, 9.13, MC-3, MC-12): identity-based (device and inode) refusal of forbidden folders for share and apply roots; Apply refuses to write into those identities, opens existing files without following links and without blocking, and refuses anything that is not a regular file.
- B13 bullets: workspace is built in a never-shared folder, excluded files deleted, then renamed into the share folder (M2; done as `runs/<run-id>/staging/` per M2 plan R10); checkpoint freezes the run's processes in the guest before the flush; baseline and workspace clones skip VM-local folder names (`node_modules` etc. of the host are not cloned; banner says "dependency folders start empty each run").
- C2: M4 is "Changes: checkpoints, `av-diff`, Review, the apply engine with journal, conflicts and undo", implementing spec 3.5 to 3.8, 9.5 to 9.8, 9.10, 9.11. Each mandatory control is closed by the step that builds its feature, with its test, not in M7. A step's plan names the test IDs that can pass at that point; cases needing a later piece are marked with the step where they first run. Before a step is planned, the sections it implements are read in full.
- C4 (preview release): "Review and apply: Marked 'Coming soon'; changes leave as an output folder" in the preview; "Real" in full v1. The preview's output folder is `runs/<run-id>/workspace/` (M2 plan R10; M6 plan S4). M4 replaces this with Review.
- A3/M5 note: the trust labels and the record (events `checkpoint`, `apply`, FILE events) belong to M5.
- Roadmap 3.4 lists only: "Checkpoints and `av-diff`. Review. The apply engine with its journal, conflicts and undo (trust-boundary code)." Trust-boundary code means a `builder-boundary` agent and an independent review (roadmap 3.3 convention; project rules: "Anything subtle or security-relevant gets an independent review before its commit").

---

## G. Open points

Silent, contradictory or dependent on another milestone.

1. Journal format and recovery. The spec gives only the file name `applies/<n>/journal.jsonl` and "lists the planned operations before any write and marks each one done". No record fields, no meaning for Finish versus Undo of a half-done apply, no place where Finish or Undo is offered (Review window? notification? run header?). ADR 0007 says out-of-space during Apply "restores the state before Apply", while the spec offers "Finish or Undo" after a crash; whether disk-full rolls back automatically is unclear. TODO-5 beyond ADR 0007 (disk quotas) stays open.
2. The applied tree. The spec defines it (baseline plus applied changes) but gives no storage, format, update rule after a partial apply, or the "recorded entry" used to skip hashing when size and mtime match. How a discarded or skipped file affects the next change set is only described as behaviour (item 27).
3. Symlink handling is contradictory. 9.6 and 9.7 treat a symlink as flagged and protected (reviewable, tickable), while AI-4 and A8 say it is "flagged and never applied" and Apply "refuses anything that is not a regular file". A8 appears to settle it for v1 (symlinks never applied; show in Review as flagged and not appliable), but the Review UI behaviour for an unapplyable ticked row is not specified.
4. Applying kinds other than add, modify, delete: "mode changed", "type changed" (for example file to symlink or file to directory) and "renamed" have no stated apply steps. Renames are presumably a write plus a delete (inferred). How a change of the executable bit alone is written (rewrite or `chmod`) and whether it gets quarantine (rule 6 covers "newly executable") is not stated. Directories: creation of missing parent folders, deletion of folders that become empty, and the mode of created folders are not specified.
5. Conflict rules. Y equals B and Y equals A are defined. Not stated: conflicts when the agent deleted a file the user modified, when the user deleted a file the agent modified (Y missing), or when both added the same path; and what Take agent's means for a deletion. Keep both when name.aviary.ext already exists is not specified. The three-column conflict view needs Baseline B, Yours Y, Agent's A; B for added files is empty (inferred).
6. Partial and held states. `changesets.state` has `partial`; `changes.decision` has `held`, `skipped`; their transitions are not defined (for example what `held` means when automatic apply is cut; whether Later changes any state; when a change set is "decided" for checkpoint retention). The 3.8 "Undo last apply" for runs with several applies (several change sets per run when the agent continues) and what Undo does to `changeStatus` (the table has `undoneAt` only) are not stated. When a second change set is built (only run end and Stop exist in v1) is unclear: a Stop checkpoint followed by a run-end checkpoint may produce two checkpoints for one run; the spec does not say if a new change set supersedes a pending one.
7. Review of a change set whose workspace moved: the workspace moves to `runs/<run-id>/workspace/` when the VM stops, but a change set is built from `checkpoints/<n>/`; `fileDiff(runId, path, checkpoint)` semantics and whether diffs are stored as blobs (13.9 says blobs hold diffs) or recomputed are open. Export `changes.patch` format for a change set with renames, binary files and mode changes is not defined.
8. Checkpoint details. B13 requires freezing guest processes before the flush; the vsock control list in 14.3 has only `flush(token)` and `flushed(token)`, with no freeze or thaw message, so a guest protocol addition is needed (touches M2/M1 guest code and amendment A1's protocol number). A paused VM during the clone and the 5 s flush timeout are given; behaviour when `pause()` or `resume()` fails, and the Stop path's 10 s SIGTERM wait followed by a checkpoint after the VM is stopped (the workspace is in `vms/<vm-id>/share/workspace/` until then), are not specified. Retry of a checkpoint is TODO-6. The 300 ms pause budget for 10,000 files assumes `clonefile` of the whole tree; with the M2 file-by-file clone walk (R10) this may not hold (needs measuring).
9. `.gitignore` parsing. "Parsed by Aviary itself" with no grammar: nested `.gitignore` files, negation, `.git/info/exclude`, global ignores, case rules. Whether ignored paths are shown in the file counts and the "+/−" header is not stated.
10. Excluded-file detection for `.npmrc`, `.pypirc`, `.yarnrc.yml` "when they contain an auth token": no detection rule. Re-checking for secrets in agent-created files with other names is not required.
11. Hidden-character scan: scope is "inside a line" for U+200B to U+200D, U+2060 and U+FEFF (so a leading BOM is not flagged, inferred); scan applies to the new content only or also to file names is not stated (S-3 wants names with bidirectional characters shown as markers).
12. av-diff interface. The spec says one process per checkpoint, sandbox `diff.sb`, read-only, no network, and `aviaryd` validates its messages, but gives no protocol (descriptors, JSON, output format), no handling for exceeding 200,000 files, and no way to hand hashes back for the "recorded entry" cache. The `av-diff` helper is an empty folder (`helpers/av-diff`) in this repo; sandbox profile name `diff.sb` is to be created (the repo's profile naming is under `sandbox/`).
13. Dependence on M5 (record): the `checkpoint` and `apply` timeline events, the FILE events from the share watcher, and the per-file history under the diff (tool call and process behind each operation) need M5. Whether M4 writes the `events` rows now or M5 adds them later is not stated. "Allow" buttons in the Review window's bottom bar ("Blocked during this run: 3 destinations") depend on M3's block records and the "Allow" rule path (10.11); M3 is built, so this can be wired in M4 or M6 (open).
14. Dependence on M6 (screens): the Review window, notifications with actions (Review, Later, Undo, Open), the Review badge in Runs and the menu bar, run header "Review 12 changes" and "Undo last apply", change status chip and Info group "Changes" are screens. The v1 screen list excludes Files tab and History, so entry points to Undo after the 2-second window and after the 10-second banner are limited to the run header ⋯ menu (inferred). Screens in the existing preview app show "Coming soon" for Review (M6 plan S4); M6 part b must replace it. Which milestone owns the Review window code (M4 per spec 16.5; the screens are in M6) needs a ruling.
15. Direct mount "done when" clause cannot be met in v1 (ADR 0006). The M4 plan needs its own closing condition: the apply-integrity suite for manual apply (all AI-ids except AI-8, AI-9, AI-18; AI-19 adapted) plus the crash and out-of-space tests of ADR 0007.
16. Automatic apply is cut but `run.changes.apply: automatic` still exists in the schema; the spec requires the key to validate and the effective configuration to show it. What v1 does when a user writes `automatic` ("refused in this version" by ADR 0006's pattern) and what message is not stated. Same for `run.changes.limits` and the 5.19 warning.
17. TODO-10 (project folder moved): only the refusal is specified; relinking stays TODO. TODO-11 (Undo in Direct mount) is moot in v1.
18. Retention interplay: undo data 30 days vs workspace and checkpoints "until every change set is decided, then 7 days"; the baseline and `applies/<n>/pre/` retention for a still-pending change set is not separately given. Retention cleanup runs hourly (13.12); the order of cleanup and a running Undo is not specified.
19. The 2-second "Undo" in the window and the 10-second banner after an automatic apply are UI timings only; for manual apply the banner is not specified (inferred: the 2-second Review window state, then the notification and run header Undo).
20. Names: the suffix of a Keep both file is written here as `name.aviary.ext`, by the naming rule of ADR 0001; the ADR does not list the suffix itself.

---

## H. The code as it stands (2 December 2026)

Nothing of M4 is built. The names below exist; no code reads or writes them yet.

### Workspace

- `daemon/aviaryd/Workspace/WorkspaceBuilder.swift` 55 to 135: `build` clones the project to `runs/<id>/baseline/`, then to `runs/<id>/staging/`, file by file with `fclonefileat` (`CloneWalk.swift` 101, 281). VM-local folders are made empty. Excluded files are deleted, `GitCleanup` runs, and staging is renamed into the VM share as `workspace` (120).
- The same file, 174 to 205: `finish` renames the workspace to `runs/<id>/workspace/` after the VM stops. `RunCoordinator.swift` 620 to 644 calls it and sets `outputFolder` (`RunSession.swift` 178). `LiveRunParts.buildWorkspace` is at 169 to 195.
- Baseline and workspace both stay on disk after a run.
- Project identity: `Workspace/ProjectCreation.swift` 16 and 88 record `volumeID` and `fileID` of the project root; `StoredProjectRecords.swift` 30 stores them. `ShareRoot.swift` 329 holds the device and inode type used for forbidden folders (A8).
- Git: `GitIndexReader.swift` (a reader in Swift), `TrackedExcluded.swift`, `GitCleanup.swift`. No code runs git.
- `docs/plans/m2-plan.md` 51: M4 must not read missing dependency folders as deletions.

### Models and storage

- `shared/AviaryKit/Sources/AviaryKit/Models/Change.swift`, `ChangeSet.swift` (`CheckpointTrigger`), `Apply.swift`; `RunChangeStatus` and `snapshotTaken` in `Models/Run.swift` 45 and 99; event kinds `checkpoint` and `apply` in `Models/Event.swift` 49.
- `daemon/aviaryd/Storage/Records.swift` 285 and 319. Schema: `Storage/Schema/Migration0001.swift` creates `checkpoints` (248), `changesets` (258), `changes` (270), `applies` (283), `direct_changes` (294), `blob_refs` (307) and `runs` (95 to 128).
- A migration is a new `Migration000N.swift`, appended to `Migrations.all` (`Migrations.swift` 22), with `SchemaVersion.current` raised (now 2). `tests/fixtures/db/tables-13.10.txt` and `SchemaDDLTests` check the tables.
- Config: keys `run.changes.apply` and `review` in `schemas/defs-v1.schema.json` 388 and after; `automatic` is refused by `Config/Meaning/VersionGate.swift` 231.

### Guest protocol

- Swift: `shared/AviaryKit/Sources/AviaryKit/Guest/ControlMessage.swift` (`GuestControlMessage` 334, `HostControlMessage` 563, decode switches 693 and 810), `BulkFrame.swift`.
- Go: `guest/linux/internal/proto/` (`control.go` 514 to 566, `run.go`, `bulk.go`). The share is mounted in `guest/linux/internal/run/configure.go` 177 to 213.
- A new message needs both sides, limits in `tests/fixtures/vsock/limits.json`, fixtures from `tests/fixtures/vsock/tools/gen_fixtures.py`, and a higher `GuestProtocol.current`.
- `flush`, `flushed` and `sensorState` are refused today as unknown. Frame limit 1 MiB; `GuestLimits.messageRoom` 64 KiB. Ports: control 1020, terminal 1021, events 1022, bulk 1023.

### Daemon API and CLI

- To add a method: `AviaryDaemonProtocol.swift` (latest is `allowRule` at 186; the header comment lists the planned change methods), the client in `XPC/DaemonConnection.swift` (240), `DaemonAPI.swift` with `respond` (376; `allowRule` at 514), a service protocol and its `Unavailable` stub in `ServeTypes.swift` with a field in `ServeServices`, the live service in `LiveServeServices.swift`, and a higher `ProtocolVersion.current` (now 1).
- Two fakes get every new method: `cli/aviary/Tests/AviaryCLITests/FakeDaemon.swift` (with `FakeDaemonCredentialStubs.swift`) and `shared/AviaryKit/Tests/AviaryKitTests/FakeDaemonCredentialStubs.swift`.
- CLI subcommands are listed in `AviaryCLI.swift` 104 to 107; `Run/PsCommand.swift` is a small example.

### Helpers, sandbox and packaging

- Go helpers live in `gateway/cmd/av-*`; `imagebuilder/` is a second Go module. `make build-go` builds into `.build/go` (Makefile 20). `helpers/av-diff/` holds only `.gitkeep`.
- `project.yml` 83 to 92 copies and signs the helpers by a fixed list, and copies `sandbox/*.sb`.
- `HelperSupervisor.swift` 39 (`HelperSpec`) and 238 to 340 start a helper under `sandbox-exec -D K=V -f profile`. Profiles take `HELPER` and `HELPER_DIR`. `Images/BaseImages.swift` 318 is the second user of `HelperSpec` and the closest model for `av-diff`.
- Sandbox tests are `tests/security/sandbox-<name>.sh`, listed in `M3_SANDBOX_TESTS` (Makefile 249).

### Tests and gates

- Integration runner: a `Scenario` is listed in `Catalog.all` (`Scenario.swift` 31) and in a names array (`m3Names` at 80); `SelfTest.swift` 115 asserts the counts.
- `m3-gate` (Makefile 251) chains `m2b-gate`, the Go checks, the fuzz targets and the sandbox scripts. `m3-integration` (262) needs `AVIARY_ALLOW_VM=1`.

### App

- `apps/Aviary/Features/Runs/RunDetailPane.swift` shows a table of values and the output folder, with Stop, Show Output Folder and Copy Run ID. There is no review screen. `ChangeStatusChip` exists; `RunsPage.swift` 126 passes `showsChange: false`.

### Files each task of the M4 plan owns

| Task | Owns |
|---|---|
| 1 | `helpers/av-diff/go.mod`, `cmd/av-diff/`, `internal/tree/`, `internal/wire/`; the `av-diff` lines of the Makefile's `build-go` |
| 2 | `helpers/av-diff/internal/textdiff/`, `internal/ignore/`, `internal/hidden/`, `internal/secretfile/` |
| 3 | `daemon/aviaryd/Changes/SafeFS/` and its tests |
| 4 | `daemon/aviaryd/Changes/Journal/` and its tests |
| 5 | `daemon/aviaryd/Storage/` files for change records, a new migration if needed, the state function in `shared/AviaryKit/Sources/AviaryKit/Models/ChangeSet.swift` |
| 6 | `ControlMessage.swift`, `guest/linux/internal/proto/`, the guest's flush handler, `tests/fixtures/vsock/` |
| 7 | `daemon/aviaryd/Changes/Plan/` and its tests |
| 8 | `daemon/aviaryd/Changes/Apply/` and its tests, `tests/integration` apply cases |
| 9 | `daemon/aviaryd/Changes/Diff/`, `sandbox/diff.sb`, `tests/security/sandbox-diff.sh`, the helper lines of `project.yml` |
| 10 | `daemon/aviaryd/Changes/Checkpoint/`, the checkpoint calls in `RunCoordinator.swift` and `LiveRunParts.swift` |
| 11 | The XPC files named above, `daemon/aviaryd/Changes/Service/`, both fakes |
| 12 | `cli/aviary` review command and the result line |
| 13 | `apps/Aviary/Features/Review/`, the entries in `RunDetailPane.swift` and `RunsPage.swift` |
| 14, 15 | The integration scenarios, the Makefile gate, `docs/traceability.md`, `docs/owner-test-plan.md` |

Task 2 gives task 1 these Go functions, fixed here so both can be built at once:
`textdiff.Diff(base, head []byte) ([]Hunk, bool)` (false when binary), `textdiff.IsBinary([]byte) bool`,
`ignore.Load(fsys fs.FS) (*Matcher, error)` with `(*Matcher).Ignored(path string, isDir bool) bool`,
`hidden.InText([]byte) bool`, `hidden.InName(string) bool`, `hidden.Display(string) string`,
`secretfile.HoldsToken(name string, content []byte) bool`.
