# Premium plan, phase E: images per agent and golden images

Date: 6 December 2026. Rulings: G6 and G7 of `docs/plans/premium-plan.md` (not reopened here).
Amendment: C58 in `docs/v1-amendments.md`. ADR 0006 has an amendment for its Images row.
Builders follow `docs/plans/builder-rules.md`.

## 1. Design

### 1.1 Names

The code already uses "golden image" for the spec's project image (`ImageID`, `img_`,
`AnyImageID.golden`, `LinuxVMRole.goldenBuild`, `GoldenImageBuilder`, folder
`images/project/`). The app shows those as "Project images".

- The G7 image is a **custom image** in code: `CustomImageID`, prefix `cimg_`, table
  `custom_images`, folder `images/custom/<cimg_id>/`. Every screen and help text says
  "golden image". Reason: the old name has its own key and retention rules; one name for two
  things would break both.
- A **session** is the build VM in which the person prepares a golden image.

### 1.2 What E2 already has

Found in the code; E2 only finishes the edges.

- `ImageLine.base(baseDefinition:agentId:guest:)` (`daemon/aviaryd/Storage/ImageQueries.swift:10-49`)
  and `baseImageKey` (`daemon/aviaryd/Images/BaseImages.swift:1241-1267`) include the agent.
- `buildBase` over XPC takes `agentId` (`BuildBaseRequest`).
- `LiveRunImages.choose` (`daemon/aviaryd/Runs/LiveRunParts.swift:792-811`) builds a missing
  base through `buildBaseIfNeeded` (line 954).

Left for E2: the app's `AppModel.baseImage` (line 275) takes the first base row only, the CLI
list does not group by agent, and old base rows may have no agent.

### 1.3 Store layout

```
images/custom/<cimg_id>/disk.raw        sealed (uchg) by DiskOps.seal
images/custom/<cimg_id>/manifest.json   ImageManifest, as for base and project images
builds/<build-id>/disk.raw              session disk until Create
vms/<vm-id>/share/                      the project copy of a session, deleted at the end
```

`DataFolder` (`daemon/aviaryd/Storage/DataFolder.swift`) gains `customImageFolder(_:)` beside
`projectImageFolder` (line 70). Reason: one place builds paths; `ImageStore.versionFolder(of:)`
already refuses a row path that is not its own.

### 1.4 Migration 8 (`daemon/aviaryd/Storage/Schema/Migration0008.swift`)

Table `custom_images`:

| Column | Type | Rule |
|---|---|---|
| id | TEXT PK | `cimg_` id |
| projectId | TEXT NOT NULL | FK `projects(id)` |
| projectPath | TEXT NOT NULL | canonical path when created |
| agentId | TEXT NOT NULL | a known agent id |
| guest | TEXT NOT NULL | `linux` |
| baseImageId | TEXT NOT NULL | the base it came from |
| sourceImageId | TEXT | the custom image an Edit started from, else NULL |
| major, minor, patch | INTEGER NOT NULL | `major = 0` (CHECK), `minor >= 0`, `patch >= 0`, not both 0 |
| tag | TEXT | NULL or a valid tag |
| digest | TEXT NOT NULL | sha256 of `disk.raw` |
| sizeBytes | INTEGER NOT NULL | allocated bytes |
| path | TEXT NOT NULL | the version folder |
| state | TEXT NOT NULL | CHECK IN (`ready`, `deleting`) |
| createdAt | INTEGER NOT NULL | epoch microseconds |
| buildId | TEXT NOT NULL | the session's build id, for the log |
| manifest | TEXT | JSON |

- UNIQUE (projectId, agentId, major, minor, patch).
- Index (projectId, agentId, tag).
- Table `custom_image_choices`: projectId, agentId, choice TEXT NOT NULL (`newest`, `none`,
  or `tag:<tag>`), PK (projectId, agentId). No row means `newest`.
- Fix-up: `UPDATE images SET agentId = 'claude-code' WHERE kind = 'base' AND agentId IS NULL`.
  It changes nothing when no such row exists and needs no rebuild.
- The `images.kind` CHECK and `vms.kind` CHECK are not changed. A session VM is a `build` row.
  Reason: SQLite cannot change a CHECK in place, and a remake (as in Migration0007) is a risk
  we do not need.
- Listed in `daemon/aviaryd/Storage/Migrations.swift:27-33`.

### 1.5 Version rule

- Shown as `v0.MINOR.PATCH`. The first image of a project and agent is `v0.0.1`.
- **Edit** of version X: same minor, patch = highest patch in that minor + 1. The tag is
  copied.
- **New**: minor = highest minor + 1, patch = 0, no tag unless one is given. With no image
  yet, New gives `v0.0.1`.
- **Newest** = highest (minor, patch). Major stays 0 (reserved).
- The number is chosen inside the write transaction that inserts the row. Reason: two Creates
  can never get the same version; the UNIQUE index backs it.

### 1.6 Tags

- A tag names one minor series. It is unique per (project, agent) across series: two series
  may not share a tag.
- Allowed: `^[a-z0-9][a-z0-9._-]{0,31}$`, and no `..`. So no `/`, no space, no upper case,
  length 1 to 32 bytes, ASCII only.
- Checked in AviaryKit (`CustomImageTag.init?(_:)`, shared by app and CLI) and again in the
  daemon store before any SQL. All SQL binds values. Reason: the daemon trusts no client.
- Rename tag renames the series (every row of that minor). An empty new tag removes it.
- `CompletionValues.isSafe` (line 151) already accepts these characters.

### 1.7 Project path

- The client sends the project root as text. The daemon:
  1. refuses text over 1024 bytes, text with NUL, and a relative path;
  2. refuses a root that is itself a symlink (`lstat`);
  3. canonicalizes with `realpath`;
  4. finds the project with `ProjectLookup.find(folder:in:)` (as `LiveImageEngine.projectId(root:)`,
     `LiveImageServices.swift:857`); an unregistered path is refused.
- A custom image is used for a run only when the run's projectId equals the row's projectId
  **and** the row's `projectPath` equals the project's current canonical path. Otherwise the
  run skips it and says so in one line. Reason: a moved or replaced folder must not get an
  image made for another tree.

### 1.8 Limits and retention

- At most 20 versions per (project, agent). Create is refused past that; the message names
  Delete. Reason: images are made by hand; there is no automatic retention.
- Delete is refused while a run or VM uses the version (the `BaseImageBuilder.activeRunsHold`
  pattern). Delete sets `deleting`, clears `uchg`, removes the folder, then the row.
- Base retention does not look at custom images: a custom disk is a full APFS clone and does
  not depend on its base file.
- Deleting a project deletes its custom images (same path as its project images).

### 1.9 Session VM

- New `LinuxVMRole.imageSession` (`daemon/aviaryd/VM/LinuxConfig.swift:6-25`), with
  `isBuild == true` and a new `mayShare` (true for `.run` and `.imageSession`). The share
  checks at `LinuxConfig.swift:~181` and `VMManager.swift:928` use `mayShare`;
  `VMStartRequest` (lines 39-97) accepts a share for `mayShare` roles only.
- Disk: an APFS clone of the base (New) or of the newest custom image of the series (Edit),
  in `builds/<build-id>/disk.raw` (VMManager lines 901-907). Profile: Small.
- Network: `BuildNetworkPolicy.make(mode:allow:)` from the project's `image.build.network`,
  registered through BuildGateways like a build. No credential reaches the VM.
- Free space: `FreeSpace.checkBuild` at start and again at Create (ADR 0007 thresholds:
  13 GB to build, pause below 2 GB).
- The session takes the `BuildQueue` turn: one session at a time; other builds wait.
- The session ends after 2 hours with no shell input, and when the daemon stops. The disk is
  deleted; nothing is saved.

### 1.10 The project copy stays off the sealed disk

1. The daemon makes the isolated workspace copy (`buildWorkspace`, `LiveRunParts.swift:253`)
   into `vms/<vm-id>/share/` and shares it read-write.
2. The guest mounts it at the project's absolute path (as `ConfigureRun.mountPath`).
   `vmLocalFolders`, `homeFiles` and `persist` stay empty.
3. Create: the host closes all shells, sends `cleanImage` (session kind). The guest unmounts
   the share, removes the empty mount point, then runs `clean.Clean(ctx, projectPath)`, which
   already fails if the project path exists in the image.
4. The host checks the answer, sends `collectManifest`, then `poweroff`, and deletes
   `vms/<vm-id>/share/`. The copy is never applied back to the project.

Reason: the copy lives on a share, never on `disk.raw`, and two independent checks (unmount,
then `Clean`'s path check) stand between it and the seal.

### 1.11 Guest changes (`guest/linux`)

- New host message `configureSession` (fields: `mountPath`, `caCertificate`, `idleSeconds`).
  It puts the agent in a new `session` kind (`control.go`, `enter(kind)` at line 329): mount
  the share, install the build CA, open the shell port, start no agent.
- In session kind the shell runs as `root`. Reason: G7 asks for a place to install tools; the
  build steps run as root too. Runs still use `agent`.
- `cleanImage` (lines 385-418) is accepted in build and session kind. In session kind it first
  unmounts and removes the mount point, then runs `Clean`, then the **session check**:
  - credential files found, by path only, never content: `.npmrc`, `.git-credentials`,
    `.ssh/id_*`, `.aws/credentials`, `.config/gh/hosts.yml`, `.docker/config.json`, `.netrc`,
    `.pypirc`, `.claude/.credentials.json`, `.codex/auth.json`, in every home under `/home`
    and in `/root`;
  - `agent` in group `sudo`, `admin` or `wheel`, or named in `/etc/sudoers` or
    `/etc/sudoers.d/*`, or uid 0 for any user but root.
- The answer carries `foundFiles: [String]` (at most 64 paths, each at most 512 bytes) and
  `privilegeFault: String?`.
- The guest protocol version is raised by one (Go and Swift `GuestProtocol`, line 22).

### 1.12 Create (the seal)

1. Check free space, the 20-version limit and the tag.
2. Close shells; `cleanImage`. A `privilegeFault` refuses Create. `foundFiles` not empty
   refuses Create unless the request has `allowFoundFiles: true`; the app and CLI set it only
   after showing the list and asking.
3. `collectManifest`, `poweroff`, wait for the VM to stop.
4. Hash the disk (as `BuildDriver.seal`, lines 719-1321), write `manifest.json`,
   `ImageStore.install(buildFolder:as:)` into `images/custom/<cimg_id>/` (rename, then seal).
5. Insert the row with the version of 1.5 in one write transaction.

### 1.13 Run start (E5)

`RunImageSettings` (`daemon/aviaryd/Runs/RunParts.swift:117-136`) gains `imageTag: String?`;
`StartRunRequest` (XPC `RunTypes.swift`) gains `imageTag: String?`.

Order in `LiveRunImages.choose`:

1. `imageTag` given: the newest ready custom image of (project, agent) with that tag. None:
   the run fails with "No golden image has the tag X for this project and agent."
2. `imageVersion` pin: unchanged.
3. Choice `tag:<t>`: as step 1. Choice `newest` (or no row): the newest ready custom image.
   Choice `none`: skip.
4. The existing chain: the project image, else the base (built when missing).

A custom image found in steps 1 or 3 must also pass the path check of 1.7. Reason: the person
made it by hand for this tree; it wins over the config-built image.

### 1.14 XPC (protocol 25 becomes 26)

New file `shared/AviaryKit/Sources/AviaryKit/XPC/CustomImageTypes.swift`.

| Call | Request | Answer |
|---|---|---|
| `listCustomImages` | `projectRoot?`, `agentId?` | `[CustomImageSummary]`: id, agentId, projectId, projectPath, tag, version text, sizeBytes, createdAt, inUse |
| `startImageSession` | `projectRoot`, `agentId`, `mode` (`new` or `edit`), `sourceId?`, `tag?` | `sessionId` (a BuildID), `state` |
| `imageSessionStatus` | `sessionId` | `state` (`starting`, `ready`, `sealing`, `done`, `failed`), `message?`, `foundFiles`, `privilegeFault?`, `imageId?` |
| `openImageSessionShell` | `sessionId`, `rows`, `columns` | `FileHandle` (as `openShell`, `ShellLimits`) |
| `createCustomImage` | `sessionId`, `tag?`, `allowFoundFiles` | `imageId`, `version`, or the found list |
| `cancelImageSession` | `sessionId` | none |
| `renameCustomImageTag` | `imageId`, `newTag?` | none |
| `deleteCustomImage` | `imageId` | none |
| `setCustomImageChoice` | `projectRoot`, `agentId`, `choice` | none |

Validation, in AviaryKit and again in the daemon: ids by `PrefixedID` parse (`cimg_`,
`bld_`); tag by 1.6; root by 1.7; agentId must be a known agent; rows and columns by
`ShellLimits`; choice one of `newest`, `none`, `tag:<valid tag>`. Reason: same pattern as
the other image calls in `AviaryDaemonProtocol.swift:138-197`.

## 2. Boundary risks and their negative tests

| Risk | Guard | Negative test (task) |
|---|---|---|
| Tag with `../x`, `/`, `..`, NUL, upper case, 33 bytes, non-ASCII | 1.6 regex, client and daemon | each refused, no row, no folder (E3a, E3b) |
| Project root relative, over 1024 bytes, with NUL, a symlink, unregistered | 1.7 | each refused before any file work (E3a) |
| Row path pointing outside `images/custom/` | `versionFolder(of:)` refuses | a row with a forged path is not deleted or booted (E3a) |
| Folder or `disk.raw` replaced by a symlink | `hasDisk` lstat regular-file check; install by rename | symlinked disk refused at boot and at delete (E3a) |
| Golden image used by another path | 1.7 projectId plus canonical path | moved project: the run skips the image and says so (E5) |
| Another project's image by tag | lookup filtered by projectId and agentId | tag of project A not found from project B (E5) |
| Project copy on the sealed disk | 1.10 unmount, then `Clean` path check | guest test: path left after unmount fails `cleanImage` (E4a); host test: share folder gone after Create and after Cancel (E4d) |
| Secrets left in the image | 1.11 session check, `allowFoundFiles` | each listed file found; Create refused without the flag (E4a, E4d) |
| Sudo for `agent` left by the root shell | `privilegeFault` | `agent` in sudo group, in sudoers.d, uid 0 user: refused even with the flag (E4a) |
| A share on a build VM (MC-2) | `mayShare` only for run and imageSession | `goldenBuild` and `baseBuild` with a share still refused (E4c) |
| Shell into a session of another kind | shell port in session kind only | `openImageSessionShell` with a run id or unknown id refused (E4d) |
| Disk full (ADR 0007) | `checkBuild` at start and at Create | start and Create refused below the threshold, no folder left (E4d) |
| Delete of an image in use | `activeRunsHold` pattern | refused while a run holds it (E3a) |
| Two Creates race for a version | version picked in the insert transaction, UNIQUE | two inserts give two versions (E3a) |
| A session left running | 2-hour idle timeout, daemon stop | timeout cancels and deletes the disk (E4d, injected clock) |

## 3. Tasks

Every task: run its package tests and `make lint`; edit only the files listed; no network, VM,
commit or app window (`builder-rules.md`). Tests never use the real `~/.aviary` or
`~/Library/Application Support/Aviary`; they use a temporary `DataFolder`.

### Task E2a: storage for custom images (builder-boundary)

Files it owns: new `daemon/aviaryd/Storage/Schema/Migration0008.swift`,
`daemon/aviaryd/Storage/Migrations.swift` (list at lines 27-33), new
`daemon/aviaryd/Storage/CustomImageQueries.swift`, new
`daemon/aviaryd/Storage/Tests/AviaryStorageTests/CustomImageQueriesTests.swift`,
`shared/AviaryKit/Sources/AviaryKit/Models/IDs.swift` (`CustomImageID` with prefix `cimg_`;
`AnyImageID.custom`, switches at lines 223 and 238).

Read: section 1.4 and 1.5; `Schema/Migration0007.swift` as the pattern;
`Storage/ImageQueries.swift:1-160`.

Build: the two tables and the fix-up line; the record type `CustomImage`; queries
`customImages(projectId:agentId:)`, `newestCustomImage(projectId:agentId:tag:)`,
`insertCustomImage(_:mode:sourceMinor:)` that picks the version in the transaction,
`renameCustomImageTag`, `markCustomImageDeleting`, `deleteCustomImageRow`,
`customImageChoice`/`setCustomImageChoice`.

Tests: the fix-up sets the agent and is a no-op the second time; version rule for New, Edit,
first image, Edit of an old minor; tag unique per (project, agent); 21st insert refused;
`major` other than 0 refused by CHECK; `AnyImageID` round trip of `cimg_`.

Acceptance: `swift build --build-tests`, `swift test --skip-build --filter 'AviaryStorageTests|AviaryKitTests'`.

Depends on: nothing. Must not touch: `ImageStore.swift`, `ProjectSettings.swift` (E3a and E5
own them).

### Task E2b: base images per agent in the app and the CLI (builder)

Files: `apps/Aviary/Core/Sources/AppModel.swift` (`baseImage` at line 275 becomes
`baseImages: [String: ImageSummary]` keyed by agent), `apps/Aviary/Features/Images/ImagesPage.swift`, `cli/aviary/ImageCommand.swift` (`List`, group by
agent), their tests.

Read: section 1.2; `ImageSummary` in `XPC/ImageTypes.swift`.

Tests: two agents each show their base; a base with no agent shows under `claude-code`.

Acceptance: `swift test --skip-build --filter 'AviaryAppCoreTests|AviaryCLITests'`.

Depends on: nothing. App task: not beside another app task.

### Task E3a: the custom image store (builder-boundary)

Files: new `daemon/aviaryd/Images/CustomImageStore.swift`, new
`daemon/aviaryd/Images/Tests/AviaryImagesTests/CustomImageStoreTests.swift`,
`daemon/aviaryd/Images/ImageStore.swift` (switches at lines 46 and 54),
`daemon/aviaryd/Storage/DataFolder.swift` (`customImageFolder`, beside line 70).

Read: sections 1.3, 1.6 to 1.8; `ImageStore.install(buildFolder:as:)`, `versionFolder(of:)`,
`hasDisk`, `allocatedBytes`; `BaseImageBuilder.activeRunsHold`.

Build: `CustomImageStore` with `resolveProject(root:)` (1.7), `install(buildFolder:row:)`,
`list`, `renameTag`, `delete` (in-use hold, `deleting`, unseal, remove), `choose(project:agent:tag:choice:)`.

Tests: every row of section 2 marked E3a.

Acceptance: `swift test --skip-build --filter AviaryImagesTests`.

Depends on: E2a.

### Task E3b: XPC types and protocol 26 (builder-boundary)

Files: new `shared/AviaryKit/Sources/AviaryKit/XPC/CustomImageTypes.swift` (with
`CustomImageTag`), `XPC/AviaryDaemonProtocol.swift` (beside lines 138-197),
`XPC/ProtocolVersion.swift` (line 9: 26), `XPC/DaemonConnection.swift` (lines 187-215),
`XPC/RunTypes.swift` (`StartRunRequest.imageTag`), new
`Tests/AviaryKitTests/CustomImageTypesTests.swift`.

Read: section 1.14; the `openShell` call at `AviaryDaemonProtocol.swift:92-99, 784-789`.

Tests: tag cases of section 2; choice parse; unknown fields ignored, a missing required field
refused; round trip of every request.

Acceptance: `swift test --skip-build --filter AviaryKitTests`.

Depends on: E2a (the id type). May run beside E3a and E4a.

### Task E4a: the guest session kind (builder-boundary, Go)

Files: `guest/linux/internal/proto/control.go` (`ConfigureSession` beside line 369; decode
switch near line 565; `CleanImage` answer fields), `guest/linux/internal/agent/control.go`
(`enter(kind)` line 329, `allowBuild`, `cleanImage` lines 385-418), new
`guest/linux/internal/clean/session.go`, `guest/linux/internal/agent/agent.go` (shell port
lines 465-472), `guest/linux/internal/run/shell.go` (user at lines 203-240), and their
`_test.go` files.

Read: sections 1.10, 1.11.

Tests: each credential path found, content never read (test with an unreadable file); sudo
group, sudoers.d line and a second uid 0 each give `privilegeFault`; mount path left after
unmount fails; a run VM refuses `configureSession` and session `cleanImage`; a session
refuses `configureRun`; caps of 64 paths and 512 bytes; protocol version raised.

Acceptance: `cd guest/linux && go test ./...`, `go vet ./...`.

Depends on: nothing. May run beside every Swift task.

### Task E4b: the Swift guest message (builder-boundary)

Files: `shared/AviaryKit/Sources/AviaryKit/Guest/ControlMessage.swift` (`HostControlMessage`
near line 876, `CleanImage` answer near 537, `GuestProtocol` line 22), its test file.

Tests: encode matches the Go decoder's field names (golden JSON shared with E4a); oversized
`foundFiles` refused on decode.

Acceptance: `swift test --skip-build --filter AviaryKitTests`.

Depends on: E4a (field names). Not beside E3b (same package, different files: allowed, but
run after it to keep one owner of `AviaryKitTests` at a time).

### Task E4c: the session VM role (builder-boundary)

Files: `daemon/aviaryd/VM/LinuxConfig.swift` (lines 6-25, ~181),
`daemon/aviaryd/VM/VMManager.swift` (lines 39-97, 882, 901-907, 928), their tests in
`daemon/aviaryd/VM/Tests/AviaryVMTests/`.

Tests: `imageSession` gets a share and a build row; `goldenBuild` and `baseBuild` with a
share are still refused; `run` unchanged.

Acceptance: `swift test --skip-build --filter AviaryVMTests`.

Depends on: nothing.

### Task E4d: the session driver (builder-boundary)

Files: new `daemon/aviaryd/Images/ImageSessionDriver.swift`, new
`daemon/aviaryd/Images/Tests/AviaryImagesTests/ImageSessionDriverTests.swift`, and
`daemon/aviaryd/Images/BuildDriver.swift` only to make `seal` and `registerNetwork`
callable (no behaviour change).

Read: sections 1.9 to 1.12; `BuildDriver.run`, `startVM`, `seal` (lines 719-1321);
`FreeSpace.checkBuild`; `BuildQueue`; `ShellRelay.open`, `ShellSlots`.

Build: `start`, `status`, `openShell`, `create`, `cancel`, idle timeout with an injected
clock. Each VM and guest step behind a protocol so tests use fakes.

Tests: every row of section 2 marked E4d; Create without `allowFoundFiles` returns the list
and keeps the session; Cancel deletes disk and share.

Acceptance: `swift test --skip-build --filter AviaryImagesTests`.

Depends on: E3a, E4b, E4c.

### Task E4e: daemon wiring (builder-boundary)

Files: `daemon/aviaryd/DaemonAPI.swift` (beside the image calls and `openShell` at
246-280), `daemon/aviaryd/LiveImageServices.swift` (construct the store and driver),
`daemon/aviaryd/ServeTypes.swift` (line 22 area), the daemon API test file.

Tests: each call validates again (bad tag, bad root, bad id) before it reaches the store.

Acceptance: `swift test --skip-build --filter AviarydTests`.

Depends on: E3b, E4d.

### Task E5: run start picks the image (builder-boundary)

Files: `daemon/aviaryd/Runs/LiveRunParts.swift` (`choose` lines 792-811),
`daemon/aviaryd/Runs/RunParts.swift` (lines 117-136), `daemon/aviaryd/LiveServeServices.swift`
(line 209), `daemon/aviaryd/Config/ProjectSettings.swift` (line 562 switch), the runs test
file.

Tests: the order of 1.13 case by case; unknown tag fails the run; moved project skips; tag
of another project not found; choice `none` falls through.

Acceptance: `swift test --skip-build --filter AviaryRunsTests`.

Depends on: E3a, E3b.

### Task E6a: app client and model (builder)

Files: `apps/Aviary/Core/Sources/DaemonClient.swift` (protocol, live, fake, beside
`buildBase` at 44, 102, 239), new `apps/Aviary/Core/Sources/GoldenImagesModel.swift`,
new `apps/Aviary/Core/Sources/ImageSessionModel.swift` (uses `TerminalLink`, as
`RunShells.addShell` 143-180), new tests.

Tests: requests sent; found-files list shown, then a second Create with the flag; errors as
one sentence; cancel on close.

Acceptance: `swift test --skip-build --filter AviaryAppCoreTests`.

Depends on: E3b. After E2b.

### Task E6b: Images page and the session modal (builder)

Files: `apps/Aviary/Features/Images/ImagesPage.swift`, new
`apps/Aviary/Features/Images/GoldenImageRow.swift`, new
`apps/Aviary/Features/Images/ImageSessionSheet.swift` (pattern: `Settings/SignInTerminal.swift`,
`ShellTerminalScreen` in `RunShellPanel.swift:313`).

Build: per agent, base row and golden rows (agent, project, tag, version, size, date; Edit,
New, Rename tag, Delete with a confirm, No first). The sheet: terminal, "Create golden
image" (with a tag field), Cancel; a step bar while sealing; the found-files list with
"Create anyway".

Acceptance: `swift build`, `swift test --skip-build --filter AviaryAppCoreTests`, `make lint`.

Depends on: E6a.

### Task E6c: "Golden image for this project" in run Settings (builder)

Files: `apps/Aviary/Features/Runs/RunSettingsTab.swift`, `apps/Aviary/Core/Sources/RunSettingsModel.swift`, its test.
A row in the Image group (not a `RunSettingKey`; `SettingKeyTable.swift` is not touched):
Newest, None, or a tag.

Acceptance: `swift test --skip-build --filter AviaryAppCoreTests`.

Depends on: E6a. After E6b.

### Task E7a: `aviary image golden` (builder)

Files: new `cli/aviary/ImageGoldenCommand.swift`, `cli/aviary/ImageCommand.swift`
(subcommand list), `cli/aviary/Tests/AviaryCLITests/FakeDaemon.swift`, new tests.

Build: `new [--tag]` and `edit <tag|id>` open the session with `Run/TerminalSession.swift`;
on shell exit ask "Create golden image?" (`Forms.confirm`); `list`, `tag <id> <new>`,
`delete <id>` (confirm, `--yes`). Plain output when piped.

Acceptance: `swift test --skip-build --filter AviaryCLITests`.

Depends on: E3b. May run beside app tasks.

### Task E7b: `run --image-tag` and completion (builder)

Files: `cli/aviary/Run/RunCommand.swift` (options from line 28),
`cli/aviary/Completion/CompletionValues.swift` (new kind `imageTags`, beside line 66; `complete`
line 118), tests. The managing session updates `docs/cli-reference.md` ("## aviary image",
line 124) so the reference test passes.

Acceptance: `swift test --skip-build --filter AviaryCLITests`.

Depends on: E7a.

### Task E8: independent review (fresh reviewer, read only)

Scope: E2a, E3a, E3b, E4a to E4e, E5. Check every row of section 2 against the code and its
test. Findings go to the managing session, which assigns fixes to the task owner's file
list.

### Order and parallel work

| Wave | Tasks |
|---|---|
| 1 | E2a, E4a (Go), E4c |
| 2 | E3a, E3b, E2b (app) |
| 3 | E4b, E5, E7a |
| 4 | E4d, E6a (app) |
| 5 | E4e, E6b (app), E7b |
| 6 | E6c (app), then the full gate, then E8 |

Never two app tasks at once. One owner per file: each file above has one task.

## 4. What cannot be exercised without a real VM

- Mount and unmount of the share in a session, and `Clean` on a real disk.
- The root shell and the session check on a real Ubuntu image.
- Boot of a custom image, and its size and hash.
- The 2-hour timeout end to end.
- A real run that picks a golden image.

### Owner test steps (paste as section 32 of `docs/owner-test-plan.md`)

```
## 32. Premium plan, phase E: images per agent and golden images

1. Open Images. Expected: one base image per agent; today's base shows under Claude Code
   and was not rebuilt.
2. Pick a registered project, agent Claude Code, press New. Expected: a sheet with a
   terminal, a prompt as root, the project at its own path.
3. In the terminal: `apt-get install -y jq`, then `touch <project>/marker`. Expected: works;
   the marker appears only in the VM, not in the project on the Mac.
4. Type tag `backend`, press "Create golden image". Expected: a step bar, then one line
   "Saved v0.0.1 (backend)". The row shows agent, project, tag, version, size, date.
5. Start a run in that project. Expected: the run says it uses golden image v0.0.1;
   `jq --version` works; `<project>/marker` from step 3 is not there.
6. Press Edit on v0.0.1, run `echo x > ~/.npmrc`, then Create. Expected: a list naming
   `/root/.npmrc` and a "Create anyway" choice. Cancel, delete the file, Create. Expected:
   v0.0.2, tag `backend`.
7. Press New again, no tag. Expected: v0.1.0.
8. Rename tag of v0.1.0 to `frontend`. Then `aviary run --image-tag frontend` in the project.
   Expected: the run uses v0.1.0.
9. `aviary run --image-tag nope`. Expected: the run fails with one sentence naming the tag.
10. Run Settings, "Golden image for this project": None. Start a run. Expected: the project
    or base image is used.
11. Edit, in the terminal `usermod -aG sudo agent`, Create. Expected: refused, no "anyway".
12. Delete v0.0.1 with No first, then Yes. Expected: the row is gone, free space grows.
13. `aviary image golden list` piped to `cat`. Expected: plain text, no colour.
14. Rename the project folder in Finder, register it again, start a run. Expected: the run
    says the golden image was made for another path and uses the base.

Not verified before this test: every step above needs a real VM.
```

## 5. Open points decided

1. Code name `CustomImage`, UI name "golden image": the code name "golden" is taken.
2. Major fixed at 0: G7 names only minor and patch steps.
3. A tag names a minor series: Edit copies it, so "frontend" keeps meaning the newest of it.
4. 20 versions per project and agent, no automatic retention: images are made by hand.
5. Root shell in the session: G7 asks for a place to install tools; runs stay as `agent`.
6. Found credential files block Create unless the person confirms: some tools need a config
   file the check cannot tell from a secret; sudo for `agent` is never allowed.
7. The choice lives in the daemon database, not in the config file: it names a daemon-held
   artefact and needs no schema change.
8. A custom image wins over the config-built project image: the person chose it for this tree.
9. One session at a time through `BuildQueue`: ADR 0007 disk thresholds on one Mac.
10. Path and projectId must both match: a moved or replaced folder must not get the image.
11. `images.kind` and `vms.kind` CHECKs unchanged: a table remake is a risk with no gain.
12. Session network from `image.build.network`: same rule as a build, no new policy.

Not found during planning: how `BuildGateways.register` and `network.attach` choose a
gateway for a role other than the two build roles (E4d reads it first), and where the guest
validates `ConfigureRun.mountPath` (E4a reuses that check for `configureSession`).

## 6. Notes from the build

- E2a left `AnyImageID.custom` out: it breaks the switches of `ImageStore.swift`. E3a adds it.
- E3a must make sure `BuildDriver.deleteVersionFoldersWithoutRow` (about line 1605) can never
  remove the folder of a custom image. E8 checks it.
- The tag rule lives in the store queries (E2a) and in `CustomImageTag` (E3b). E3b makes the
  queries use the one type, or proves by a test that both refuse the same tags.
- E8 checks whether the fix-up of migration 8 can leave two current base versions in one line.
- The build id prefix in the code is `build_`, not `bld_` as section 1 says.
- E4d adds the new session limits to `tests/fixtures/vsock/limits.json` on both sides and a
  test that `GuestChannels` refuses `sessionCleaned` from a run VM.
- E8 checks the agent id format of `CustomImageTypes.swift` against the agent definitions.
- A session VM has no Rosetta (E4c). Recorded as a known limit for the owner's test.
- `ProjectSettings.swift` is in `daemon/aviaryd/Daemon/Service/`. Builds run in
  `images/.building/<build-id>/`.
- Open after E5, for E4e: a run on a custom image shows "base image" in its banner (its
  version is nil); show the custom version and tag. A crash between the install and the row
  insert leaves a custom image folder with no row; the restart sweep must remove such a
  folder and must keep every folder that has a row. E8 checks both.
- The project path of a custom image must equal the project's root folder exactly.
- E4d added a `.session` kind in `GuestChannels.swift` and `VMManager.swift`: without it a
  session VM could not open a shell. A golden image has its own manifest type.
- E4e is cut in two. E4e-1 (done): the API checks in `DaemonAPI.swift` and `ServeTypes.swift`.
  E4e-2 (open): the live service and its wiring, the project copy (look at `WorkspaceBuilder`;
  it needs a run id and writes under `runs/`, so a session needs its own folder), the run
  banner, the sweep of custom folders with no row, `endAll` at daemon stop.
