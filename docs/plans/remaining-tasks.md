# Remaining tasks (written 11 December 2026, at commit `9fcd436`)

Status 12 December 2026: group L and tasks V1 to V5, V7, V8 are done (`ce91092`, `f76d00e`,
`a0ff8f1`, and the commit of this change). V6 waits for the owner's yes. C1 is done (`docs/reviews/chain-rule-review.md`). Groups K, S, H, G are open.

This file turns the open list of `docs/HANDOVER.md` (section 14, "Resume point, 11 December
2026 evening") into tasks a smaller model can build one at a time. It adds detail to
`docs/plans/next-version-plan.md`; it changes no decision of that plan.

## 0. How to use this file

- Read `.claude/rules/project.md`, `docs/plans/builder-rules.md` and
  `docs/plans/next-version-plan.md` sections 0.2 and 0.3 first. Those rules and commands apply
  to every task here. The short names `d:`, `k:`, `kt:`, `a:`, `c:`, `gw:`, `g:` are the ones of
  that plan (line 64).
- Build the groups in the order of section 1. Inside a group, build in number order.
- Who: **builder** is the `builder` agent, **boundary** is `builder-boundary` (needs negative
  security tests and an independent review before its commit), **manager** is the managing
  session (only it may boot a VM, use the network, commit, push or write under `docs/`).
- Line numbers are from commit `9fcd436`. They move. When a task says "find with", run that
  search first.
- Every build and test runs under `scripts/timed.sh <minutes> <log> <command...>`: 10 minutes
  for one package, 20 for an Xcode run, 45 for one VM scenario. Logs go to `.build/test-logs/`.
- A task is done when each "Prove" command exits 0 and `make lint` is clean for its files.
- Numbers in force now: XPC protocol 42 (`k:XPC/ProtocolVersion.swift:9`), guest protocol 9
  (`g:proto/limits.go:52` and `k:Guest/ControlMessage.swift`), schema 11
  (`d:Storage/Schema/SchemaVersion.swift:3`). Next free amendment: C88. Next free section of
  `docs/owner-test-plan.md`: 58. A task that changes the XPC surface, a guest frame or the
  schema raises the matching number by one and says so in its reply.

## 1. Order

| Order | Group | Tasks | Who | Blocked by |
| --- | --- | --- | --- | --- |
| 1 | V: VM scenarios on the current code | V1 to V8 | manager, V7 builder | nothing |
| 2 | L: resume review leftovers | L1 to L6 | builder, L6 manager | nothing |
| 3 | C: chain rule review | C1, C2 | manager (review), builder | nothing |
| 4 | K: containers in the run | SK-1, SK-2, K1 to K9 | mixed | the two spikes |
| 5 | S: the Mac's SSH key on request | SS-1, S1 to S7 | mixed | spike SS-1 |
| 6 | H: the run in herdr (dropped 15 December 2026) | H1, H2, H2b built as CLI commands | - | - |
| 7 | G: gate, screenshots, release | G1 to G4 | manager | all above |
| 8 | D: Claude Desktop sessions in a run over SSH (`docs/plans/desktop-ssh-plan.md`) | SD-1, D1 to D6 | mixed | spike SD-1 (needs the owner at Desktop) |

Groups V, L and C touch different files and may run side by side. Owner's decision (12 December 2026):
release 0.2.0 only after groups K, S and H are built, not after F. Stage G of the next version
plan (the agent browser) is not here: it gets its own plan and the owner's approval first.

A task marked "(spike)" in K, S and H depends on a fact the spike must prove. Where a name
comes from the spike it is written as (SK-1), (SK-2), (SS-1) or (SH-1). The manager writes the
spike's result into this file before the first task of that group starts.

---

## 2. Group V: VM scenarios not yet run on the current code

All scenarios are registered in `tests/integration/runner/Scenario.swift:32-71`. The command
for one scenario is:

```
AVIARY_ALLOW_VM=1 scripts/timed.sh 45 .build/test-logs/<name>.log make test-integration SCENARIO=<name>
```

### V1. Preflight (manager)

1. `df -g /` : stop when free space is under the threshold of `docs/adr/0007` (5 GB for a run,
   base image target plus 5 GB for a build).
2. `scripts/timed.sh 20 .build/test-logs/build.log swift build` then
   `scripts/timed.sh 10 .build/test-logs/int-build.log make integration-build`.
3. The image template changed in stage R (`imagebuilder/templates/base-user-data.tmpl`, the
   sudo front at lines 94 to 100 and 277 on) and the guest is protocol 9, so the base image
   must be rebuilt before any run scenario: run scenario `build-base` with the command above
   (limit 45).
4. `"$(swift build --show-bin-path)/aviary-integration" --dry-run all` must exit 0.
- Done when: all four pass. Record the free disk before and after.

### V2. `c9-access-session` (manager)

- File: `tests/integration/runner/RunAccessScenarios.swift:172`.
- Expected: 7 of 7 checks pass.
- On a failure: read the log's failed check, fix the product (not the check) unless the check
  itself is wrong, and run it again once. Do not rerun unchanged.

### V3. `r-root-once` (manager)

- File: `tests/integration/runner/RunRootScenarios.swift:150`.
- Expected: every check passes; `sudo` raises a request, "once" lets one command run, the
  grant file `/etc/sudoers.d/aviary-run` is gone afterwards. Record the count.

### V4. `r-root-session` (manager)

- File: `RunRootScenarios.swift:199`. Expected: after "session" a second `sudo` runs with no
  new request; the grant stays until the run ends. Record the count.

### V5. `r-root-deny` (manager)

- File: `RunRootScenarios.swift:239`. Expected: the command is not run, the file it would
  make is absent, no grant file exists. Record the count.

### V6. `f5-codex-chatgpt` (manager)

- File: `tests/integration/runner/RunCodexChatGPTScenario.swift:15`.
- Needs the owner's `codex login` on this Mac (`~/.codex/auth.json`). The scenario's warm-up
  now stores the sign-in first. Never print or log a token.
- Expected: one prompt gets an answer, the trace shows the calls, and the marker search
  (`search(marker:in:)`, line 183) finds no token text on the VM's disk.
- If there is no sign-in: skip, and say so in the owner's test plan (V8).

### V7. New scenario `e7-mac-sync` (builder writes, manager runs)

Stage E7 has no scenario yet (`next-version-plan.md:706-713`).

- Files: new `tests/integration/runner/RunMacSyncScenario.swift`; one line in
  `tests/integration/runner/Scenario.swift` (add `MacSyncScenario()` after
  `CodexChatGPTScenario()` at line 71).
- Read first: `RunShareVisibilityScenario.swift:8-60` (the shape of a hosted scenario, how it
  changes a file on the Mac side), `RunRootScenarios.swift:98-131` (the `start` helper with a
  guest and checks), `RunApplyKit.swift` (apply from a scenario),
  `cli/aviary/Run/ReviewMacSync.swift` (how the CLI lists sync conflicts and takes the Mac's
  version).
- Do: `struct MacSyncScenario: Scenario` with `name: "e7-mac-sync", task: 0, boots: true`.
  It works only in the scenario's own root (never the real `~/.aviary`). Checks, in order:
  1. Start a run on a fixture project with the file `notes.txt` holding `one`.
  2. On the Mac, write `two` to the project's `notes.txt`. Within 5 seconds a guest `cat` of
     the workspace's `notes.txt` prints `two`. Poll every 250 ms; no fixed sleep.
  3. In the guest, write `guest` to `notes.txt`; on the Mac write `mac` to the same file. The
     conflict list of the run (the call `ReviewMacSync.swift` uses) holds `notes.txt`.
  4. The guest still reads `guest` (a conflict never overwrites the VM's file).
  5. Take the Mac's version for `notes.txt` (`takeMacVersion`); the guest reads `mac`.
  6. In the guest, make `new.txt`; stop the run; apply; the project on the Mac has `new.txt`.
- Prove (builder): `scripts/timed.sh 10 .build/test-logs/int-build.log make integration-build`
  and `"$(swift build --show-bin-path)/aviary-integration" --dry-run e7-mac-sync` exit 0.
- Prove (manager): the scenario command above, 6 of 6.

### V8. Records (manager)

- `docs/owner-test-plan.md`: new section 58 "Next version, stages E, F and R on real VMs":
  one line per scenario of V2 to V7 with date, result and count, and what was not exercised.
- `docs/maps/README.md` and `docs/maps/gateway-guest.md`: add the new scenario file.
- `docs/HANDOVER.md`: strike point 1 of the open list.
- Commit and push.

---

## 3. Group L: resume review leftovers

Source: `docs/reviews/resume-carry-review.md`, "Fixed" section: S4 (a) and (c) and the nits N1
to N4 are open. One builder may take L1 and L2 together; L3 to L5 are one builder each because
they touch different files.

### L1. Test: a moved project folder refuses the carried build (S4 a) (builder)

- Code under test: `d:Runs/LiveRunParts.swift:307-345`, `buildCarriedWorkspace`. It compares
  the project folder's device and inode with the source run's `project-root.json`
  (`RunProjectIdentity.read`, line 323) and throws `.shareRefused`.
- Find the type that owns the function and how tests build it:
  `grep -n "struct \|final class \|actor " daemon/aviaryd/Runs/LiveRunParts.swift` and
  `grep -rln "LiveProjectShare" daemon --include="*.swift"`.
- File: new `d:Runs/Tests/AviaryRunsTests/LiveCarriedWorkspaceTests.swift`. No other file.
- Tests, each in a temporary data root:
  1. `aCarryIntoAReplacedProjectFolderIsRefused`: write a `project-root.json` for the source
     run that names another device and inode (use `RunProjectIdentity.write` with a
     `FolderIdentity` whose inode is the real one plus 1); call `buildCarriedWorkspace`;
     expect `AviaryError` with code `.shareRefused` and a message that contains "moved or
     replaced".
  2. `aDamagedIdentityFileIsRefused`: write `{` into the source's `project-root.json`; expect
     an error, and expect that no share folder content was made for the new run.
  3. `aMatchingFolderIsBuilt`: the recorded identity equals the folder's; the call succeeds
     and the new run's `project-root.json` holds the same identity (line 339).
- If the live type cannot be built in a test without a VM, stop and report which dependency
  blocks it. Do not add a fake around the code under test.
- Prove: `swift test --filter LiveCarriedWorkspaceTests`.

### L2. Test: restart recovery settles a carry (S4 c) (builder)

- Code under test: `d:Runs/RunCoordinator.swift:1178-1214`, `recoverOne`; lines 1207 to 1211
  call `carrier.settleCarry(run:)`.
- Read first: `d:Runs/Tests/AviaryRunsTests/RunResumeCarryTests.swift:10-52` (`FakeCarrier`
  and how the suite builds its world), and find the existing recovery tests with
  `grep -rn "recover" daemon/aviaryd/Runs/Tests --include="*.swift" -l`.
- File: add tests to `RunResumeCarryTests.swift` only. If `FakeCarrier` does not record
  `settleCarry` calls, add that recording to it in the same file.
- Tests:
  1. `aStartingRunThatCarriedIsSettledAtRecovery`: store a run in state Starting with
     `resumeOf` set, run the coordinator's recovery, expect exactly one `settleCarry` call
     with that run's id and the run stored as `.interrupted`.
  2. `recoveryLogsWhatTheCarrierSays`: the fake returns one text; expect it in the log sink
     with the prefix `Run <id>: `.
- Prove: `swift test --filter RunResumeCarryTests`.

### L3. A file name that is not UTF-8 refuses the resume early (N1) (builder)

- Fault: `d:Workspace/CarriedWorkspace.swift:121-135`, `mirror` checks the path as text. A
  decided row stored as `/base64:...` (`DiffPath.storedKey`,
  `d:Changes/Diff/DiffPath.swift`) fails that check after the run exists, so the build fails.
- Decision: refuse before a run exists, with a clear reason. No byte-path rewrite.
- Files: `d:Changes/Service/ChangeServiceCarry.swift`, the protocol `RunChangeCarrying` (find
  with `grep -rn "protocol RunChangeCarrying" daemon`), `d:Runs/RunCoordinator.swift` (the
  `.pending, .partial` case near line 2540), `FakeCarrier` in `RunResumeCarryTests.swift`,
  and a test file beside `ChangeServiceCarryTests.swift`.
- Do:
  1. Add `func carryProblem(source: RunID) async -> String?` to the protocol and to
     `ChangeService`. It reads the source's change rows (read only) and returns
     `"one of its changed files has a name that is not valid text, so its undecided changes
     can't be carried"` when any decided row's stored path starts with `/base64:`; else nil.
  2. In `RunCoordinator`, after the existing `parts.workspaces.carryProblem` check, call the
     new function and return `.refused(problem)`.
- Tests: a source with one base64 row is refused and no run row is created; a source with
  only text paths is not refused.
- Prove: `swift test --filter AviaryChangesTests` and `swift test --filter RunResumeCarryTests`.

### L4. The "incomplete" warning follows the carry (N2) (builder)

- Fault: when the source's change set is incomplete (H4), the new run's set is not marked, so
  "The agent's last writes may be missing." (`k:XPC/ChangeTypes.swift:10`) is lost.
- Find: `grep -rn "incomplete" daemon/aviaryd/Changes --include="*.swift" | grep -v Tests`.
  The summary reads `set.incomplete` at `d:Changes/Service/ChangeServiceSupport.swift:131`.
- Files: `d:Changes/Service/ChangeServiceCarry.swift`, `d:Changes/Service/ChangeServiceSupport.swift`,
  `d:Changes/Service/Tests/.../ChangeServiceCarryTests.swift` (find the exact folder with
  `find daemon -name ChangeServiceCarryTests.swift`).
- Do: in the summary, a set is shown incomplete when its own flag is set **or** when a run
  carried into it (`carriedInto` equals this run) has an incomplete set. Add one read query
  for that; do not change the schema.
- Tests: source incomplete, carried: the new run's summary has the warning; source complete:
  no warning; an incomplete source that is released (carry undone): the new run has no warning.
- Prove: `swift test --filter ChangeServiceCarryTests`.

### L5. A busy project gives a resume its own message (N3) (builder)

- Fault: `d:Changes/Service/ChangeServiceCarry.swift:17` calls `claimAfterCleanup`
  (`ChangeServiceSupport.swift:87`), which throws the apply message when an apply, Undo or
  discard holds the project.
- Decision: keep failing at once; change the words. No waiting.
- File: `ChangeServiceCarry.swift` and its tests.
- Do: catch the claim's error in `carry` and throw `AviaryError(.invalidState, message:
  "The run <id> can't be resumed right now: an apply, Undo or discard of this project is
  still running. Try again when it has ended.")`. Other errors pass unchanged.
- Test: hold the claim (as the existing claim tests do), call `carry`, expect that message
  and that the source's status is unchanged.
- Prove: `swift test --filter ChangeServiceCarryTests`.

### L6. A source older than H36 (N4) and records (manager)

- N4 is recorded, not changed in code: add to amendment C87 in `docs/v1-amendments.md` (line
  1938 on) one paragraph: a source run with no `project-root.json` is checked only against
  the project's record, which is refreshed at each start (H35), so a replaced folder passes;
  the per-file apply checks still protect the project.
- Update `docs/reviews/resume-carry-review.md` "Fixed" section with L1 to L5.
- Strike point 2 of the handover's open list. Commit and push.

---

## 4. Group C: review of the chain rule

### C1. Review (manager, or an independent reviewer on the stronger model)

Read only. Scope: `d:Runs/RunCoordinator.swift:2390-2520` (`resumeCheck`, `releaseChain`,
`chainRuns`, `liveRun`, `resumeTarget`), every use of `chainStarts`
(`grep -n "chainStarts" daemon/aviaryd/Runs/RunCoordinator.swift`), and
`d:Daemon/Service/DaemonAPI.swift:155` (`startRun`). Write `docs/reviews/chain-rule-review.md`
with findings as Blocker, Should-fix, Nit. Questions to answer:

1. Is `chainStarts[root]` released on every path after line 2433: a start that throws, a
   client that goes away (`StartWatch`, `DaemonAPI.swift:162-167`), a failed carried build?
2. Between the last `await` and line 2427, can two resumes of one chain both pass?
3. `liveRun` picks the largest id text (line 2487). Are run ids ordered by time as text?
4. A stored run left Queued or Starting by a crash: does it block the chain for ever, or does
   recovery (line 1178) move it to Interrupted before any resume is answered?
5. `chainRuns` leaves out runs of another agent. Can a chain then have two live runs?
6. What does the app do with the `.live` answer (`a:Core/Sources/AppModel.swift`, find with
   `grep -n "live" apps/Aviary/Core/Tests/RunDeleteResumeTests.swift`)?

### C2. Fixes (builder, one task per finding)

The manager writes one task per Blocker and Should-fix in this file, in the form of group L:
fault, files, do, tests, prove. Tests go into
`d:Runs/Tests/AviaryRunsTests/RunResumeChainTests.swift`.

---

## 4b. Group N: start a new run from the app (owner, 14 December 2026)

The owner asked for a New Run flow in the app and approved the design below in words. Order:
N first, then K, S, H. It goes out in 0.3.0.

- Where: a "New Run" button in the main window and in the menu bar popover (its ⌘N today only
  opens the Runs page), and ⌘N in the app's menu.
- The sheet, main part: the project folder (the Mac's open panel), the agent, the model and the
  effort. Part "More" (folded): network mode and allow list, files mode, guest user (agent or
  root), change apply mode, VM CPUs and memory, profile.
- Start sends `StartRunRequest` with `detached: true`, the same way `resumeRun` does, then opens
  the run's page on its Terminal tab.
- The app remembers the last choices per folder (no secret in them).
- The daemon stays the judge: the sheet sends only what the person chose; refusals show as the
  daemon's message. A choice that widens the posture (network open, root) shows the same warning
  text the CLI shows.

## 5. Group K: containers in the run

Decisions: `next-version-plan.md:860-896`. Nothing of stage K is built; commit `d52203d`
changed only the plan. Podman rootless with the `docker` command and Compose; a pull-through
image cache on the Mac under the data root; a Containers tab; the Images page with two tabs.
Never use Docker Desktop or `docker` on the Mac.

### SK-1. Spike: Podman and Compose in the guest (manager, boots a VM, uses the network)

1. Start a run with the bash agent in Open network mode in a scenario root.
2. In the run: `sudo apt-get install -y podman podman-docker uidmap slirp4netns fuse-overlayfs`
   (answer the root request "session"). Note each package's version and the installed size
   (`df` before and after).
3. Install the Compose v2 plugin: record where it came from (Ubuntu package
   `docker-compose-v2` if the image's release has it, else the upstream release file with its
   SHA-256).
4. `systemctl --user enable --now podman.socket`; `export DOCKER_HOST=unix://$XDG_RUNTIME_DIR/podman/podman.sock`.
   Record whether a user systemd session exists for the agent user in the VM, and what is
   needed if not (`loginctl enable-linger agent`).
5. Write a `compose.yaml` with two services (`nginx:alpine` and `redis:alpine`, a published
   port 8080) and run `docker compose up -d`, `docker ps`, `curl localhost:8080`,
   `docker compose down`.
6. Record: which registry hosts the gateway saw (Network tab); whether pulls work through the
   gateway's TLS inspection with the run's CA (where Podman needs the CA:
   `/etc/containers/certs.d` or the system store); whether rootless needs `/etc/subuid` and
   `/etc/subgid` lines for `agent`; the storage driver in use; memory use at idle.
7. Write `docs/spikes/sk1-podman-compose.md` and fill "Result of SK-1" below.

Result of SK-1 (14 December 2026, `docs/spikes/sk1-podman-compose.md`): Ubuntu packages podman 4.9.3, podman-docker, uidmap, slirp4netns, fuse-overlayfs and docker-compose-v2 2.40.3; socket `/run/user/1000/podman/podman.sock` after `loginctl enable-linger agent`; the system CA store is enough; subuid and subgid lines already exist.

### SK-2. Spike: the pull-through cache on the Mac (manager, uses the network)

1. Decide what serves the cache. First choice: a small Go helper in `gateway/` (a new
   command `av-registry`) that implements the read side of the OCI distribution API
   (`GET /v2/`, manifests by tag and digest, blobs by digest) and fetches upstream on a miss.
   Check the Go module cache for what is already there (`GOFLAGS=-mod=mod` is not allowed;
   builders have no network). If a new module is needed, the manager fetches it as an
   approval-point download.
2. Prove with a throwaway version: point the VM's `/etc/containers/registries.conf` at it as
   a mirror for `docker.io`; pull an image of 500 MB or more twice from two runs; the second
   pull makes no upstream request (count them in the helper's log).
3. Record: the folder layout under `<data root>/registry-cache/` (blobs by digest, manifests
   by repository and tag, a last-used time), how upstream auth tokens are fetched
   (`auth.docker.io`), how the VM reaches the cache (through the gateway, by which host name
   and port), and how a digest is verified before a blob is served.
4. Write `docs/spikes/sk2-registry-cache.md` and fill "Result of SK-2" below.

Result of SK-2 (14 December 2026, `docs/spikes/sk2-registry-cache.md`): helper `av-registry` (Go stdlib only, no new module) on a Mac loopback port; blobs and manifests by digest, verified while written; tags under `tags/<repo>/_tags/<tag>`, checked upstream on each request; anonymous token from auth.docker.io only. Two pulls of python:3.12: the first made 21 upstream requests, the second one tag check. Proposed VM path: the reserved name `registry.aviary.internal`, forwarded by the gateway like `mac.aviary.internal`; the mirror is offered only to runs whose policy allows the registry hosts. Open for K2's review: a cached blob is served for any repository name (safe only for anonymous pulls).

### K1. Image: Podman, Compose and the mirror setting (builder) (spike)

- Files: `imagebuilder/templates/base-user-data.tmpl` (the `apt-get install` line at 225, and
  a new `write_files` entry before `runcmd` at line 102),
  `imagebuilder/internal/seed/testdata/user-data.golden`, `user-data-codex.golden`,
  `imagebuilder/internal/seed/render_test.go`, new `imagebuilder/internal/seed/containers_test.go`.
- Do: add the packages of (SK-1) to the install line. Add
  `/etc/containers/registries.conf.d/50-aviary-mirror.conf` that names the mirror of (SK-2)
  for every registry (`unqualified-search-registries = ["docker.io"]` and one
  `[[registry]]` block with `prefix = "*"`, as (SK-2) proved). Add the subuid and subgid
  lines and the linger step if (SK-1) says so. Raise the base image version (find with
  `grep -rn "baseVersion\|imageVersion" imagebuilder daemon/aviaryd/Images --include="*.go" --include="*.swift" | head`).
- Tests: the rendered user-data holds each package name, the mirror file with mode 0644, and
  no line that gives the agent root. Regenerate the golden files as the existing render test
  describes.
- Prove: `cd imagebuilder && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./internal/seed/...`.

### K2. The Mac cache helper (boundary) (spike)

- Files: as (SK-2) decided; expected `gateway/cmd/av-registry/main.go`, new package
  `gw:registry` (`cache.go`, `upstream.go`, `handler.go`, tests, one fuzz target for the
  manifest parser), `sandbox/registry.sb`, `tests/security/sandbox-registry.sh`.
- Rules: the helper treats everything from a registry as hostile. It verifies each blob's
  SHA-256 against the requested digest before it is stored or served; writes to a temporary
  name and renames; caps one blob at 8 GiB and one manifest at 4 MiB; accepts only the media
  types of OCI and Docker v2 manifests; refuses a repository name or reference that does not
  match the OCI grammar; never follows a redirect to a host the run's policy does not allow;
  serves `GET` and `HEAD` only (no push, no delete).
- Negative tests: a wrong digest, an over-long manifest, `..` in a name, a redirect to a
  host that is not allowed, a push, a truncated blob.
- Prove: the Go gateway command for `registry`; `tests/security/sandbox-registry.sh`.
- Review: independent, before the commit.

### K3. Daemon: start the cache, storage, size limit (builder)

- Files: `d:Storage/DataFolder.swift` (add `registryCache`, beside `downloads` at line 25),
  `d:Gateway/HelperSupervisor.swift` (start `av-registry` like the other helpers), a new
  `d:Images/RegistryCacheStore.swift` (list entries, size, remove one, clear, enforce the
  limit by oldest last-used), the setting key `images.containerCacheLimitGiB` (default 20) in
  `k:XPC/SettingKeyTable.swift`, tests.
- The VM reaches the cache only through the gateway; upstream fetches obey the run's allow
  list and raise an access request for a new registry host (stage C).
- Prove: `swift test --filter AviaryImagesTests`, `swift test --filter AviaryGatewayTests`,
  `make schemas-write` then `make schemas`.

### K4. Guest: container list and log frames (boundary)

- Files: `g:proto/control.go` (new frames, modelled on `AccessRequest` at lines 1180-1300),
  `g:proto/limits.go` (protocol 10), new `g:run/containers.go` and `containers_test.go`,
  `g:proto/fuzz_test.go`, `k:Guest/ControlMessage.swift` (the cases at lines 459-476 and
  982-996, a constant `firstContainersProtocol = 10` beside line 56),
  `kt:GuestFrameTests.swift`.
- Frames: guest to host `containers` (a list: id, name, image, state `running`, `exited` or
  `created`, exit code, ports, started time, Compose project; at most 200 rows, each text at
  most 256 bytes) and `containerLog` (id, a chunk of at most 32 KiB, a sequence number);
  host to guest `containerWatch` (on or off), `containerLogWatch` (id, on or off),
  `containerAction` (id, `start`, `stop`, `restart` or `remove`).
- Do: the guest reads Podman's API on the agent user's socket of (SK-1), every 2 seconds
  while watched. Container names and log bytes come from the agent: clean control characters
  from names as `CleanAccessReason` does (line 1381); pass log bytes as bytes.
- Negative tests: an over-long list, a bad state word, an id with `/`, a log chunk over the
  limit, an action on an id that is not in the last list.
- Prove: `cd guest/linux && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./internal/proto/... ./internal/run/...`
  and `swift test --filter AviaryKitTests`.

### K5. Daemon and XPC: containers of a run (builder)

- Files: new `k:XPC/ContainerTypes.swift`, `k:XPC/AviaryDaemonProtocol.swift`,
  `k:XPC/ProtocolVersion.swift` (43), `d:Runs/RunSession.swift`, `d:Runs/RunCoordinator.swift`
  (handle the new guest frames beside the `accessRequest` handling; find with
  `grep -n "accessRequest" daemon/aviaryd/Runs/RunCoordinator.swift`),
  new `d:Daemon/Service/ContainerRequests.swift`, `d:Daemon/Service/DaemonAPI.swift`, tests.
- Calls: `containers(run)` returns the last list; `containerLog(run, id, after: sequence)`
  returns up to 256 KiB; `containerAction(run, id, action)`; `containerImages()`,
  `removeContainerImage(repository, tag)` and `clearContainerImages()` for the Mac cache (K3).
- Prove: `swift test --filter AviaryKitTests`, `AviaryRunsTests`, `AviarydTests`.

### K6. App: the Containers tab (builder)

- Files: `a:Features/Runs/RunTracePage.swift` (add `case containers = "Containers"` to
  `TraceTab` at lines 8-20 after `network`, and its cases in the switches near 282 and 367),
  new `a:Core/Sources/RunContainersModel.swift`, new `a:Features/Runs/RunContainersTab.swift`,
  tests in `a:Core/Tests/RunContainersModelTests.swift` and a render test in
  `a:Tests/AviaryAppTests/`.
- Do: rows grouped by Compose project: name, image, a state chip, ports, uptime; buttons
  Start, Stop, Restart, Remove (Remove asks first). A click on a row opens its log on the
  right, streamed while the tab is open, with search and a Follow switch. The model is pure
  and polled like `RunNetworkModel.swift`. The empty state says "No containers in this run.
  `docker` and `docker compose` work in the run's terminal."
- Prove: `swift test --filter AviaryAppCoreTests`, the Xcode command for the new render suite.
- Screen for the owner: the tab with two running and one exited container and an open log.

### K7. App: the Images page with two tabs (builder)

- Files: `a:Features/Images/ImagesPage.swift` (482 lines; split it), new
  `a:Features/Images/VMImagesTab.swift`, `a:Features/Images/ContainerImagesTab.swift`,
  new `a:Core/Sources/ContainerImagesModel.swift`, tests.
- Do: tabs "VM images" and "Container images". VM images: one card per image with agent,
  base, size, age, the runs built on it, Rebuild and Remove; every action of the current
  page is kept (`buildControls` line 251, `projectEntry` 295, `goldenAgent` 339,
  `deleteMessage` 407). Container images: repository, tag, size, last used, the runs that
  used it; Remove, Clear all, and the cache's size against its limit.
- Prove: `swift test --filter AviaryAppCoreTests`, the Xcode render suites of the page.
- Screens for the owner: both tabs.

### K8. CLI and the guide (builder)

- Files: new `c:Run/ContainersCommand.swift`, `c:AviaryCLI.swift` (register it in the list at
  lines 148-154), `c:Tests/AviaryCLITests/ContainersCommandTests.swift`,
  `d:Runs/AgentGuide.swift`, `d:Runs/Tests/AviaryRunsTests/AgentGuideTests.swift`.
- Do: `aviary containers <run>` (a table, `--json`) and
  `aviary containers logs <run> <name> [--follow]`. Container names are printed through
  `SafeText` (`c:Run/SafeText.swift`). The guide gains, for guest protocol 10 and later:
  "`docker` and `docker compose` work here (Podman, no root needed). Published ports are
  reached from the Mac through the run's port forwarding."
- Prove: `swift test --filter AviaryCLITests`, `swift test --filter AgentGuideTests`,
  `make cli-reference` then `make cli-reference-check`.

### K9. Scenario, records, review, gate (manager; a builder may write the scenario)

- Scenario `k-containers` in new `tests/integration/runner/RunContainersScenario.swift`,
  registered in `Scenario.swift`: `docker compose up -d` of two services; the list frame
  shows both as running; a log line arrives; a second run pulls the same image with no
  upstream request; deleting the first run leaves the cache entry.
- Records: amendment C88, owner test plan section 59, `docs/maps/`, the handover.
- Independent review of K2 and K4. Then the stage gate (G1).

---

## 6. Group S: the Mac's SSH key on request

Decisions: `next-version-plan.md:836-858`. The private key never enters the VM. The daemon
talks to the Mac's own SSH agent and never reads a key file. The model for a new request kind
is stage R: commit `6827382` shows every file a kind touches.

### SS-1. Spike: TCP port 22 through the gateway (manager, boots a VM)

1. Read `gw:netstack/netstack.go:197-206` (`SetTCPHandler`) and `gw:netstack/gateway.go` to
   see where TCP is handed to the proxy, and `gw:policy` for the shape of a rule.
2. Prototype a plain TCP pass rule: host name and port 22, no inspection, the destination
   address taken from the gateway's synthetic DNS answer for an allowed host.
3. Prove in a VM: `ssh -T git@gitlab.com` reaches the server's banner when `gitlab.com` is
   allowed, and is dropped when it is not. Record how the exchange is written to the records
   (a new kind `tcp` with host, port, bytes in and out, duration) and how the Network tab
   should show it.
4. Check what `SSH_AUTH_SOCK` forwarding needs in the guest: a Unix socket owned by the agent
   user, and the agent protocol messages in use (`SSH_AGENTC_REQUEST_IDENTITIES` 11,
   `SSH_AGENTC_SIGN_REQUEST` 13; everything else refused).
5. Write `docs/spikes/ss1-ssh-tcp.md` and fill "Result of SS-1" below.

Result of SS-1: (to be filled: the rule's shape, the record kind, the handler's place)

### S1. Kit: the kind `ssh` (builder)

- Files: `k:XPC/AccessRequestTypes.swift` (`case ssh` after `root` at line 13, with its doc
  comment), `kt:AccessRequestTypesTests.swift`, `make schemas-write`.
- For kind `ssh`: `target` is the key's comment (cleaned, at most 256 bytes), `reason` is
  the host the VM is connected to on port 22, answers offered are deny, once and session
  (never project).
- Prove: `swift test --filter AviaryKitTests`, `make schemas`.

### S2. Gateway: the TCP pass rule (boundary) (spike)

- Files: as (SS-1) recorded, in `gw:netstack`, `gw:policy`, `gw:proxy`, with tests.
- Rules: only port 22; only a host the run's policy allows (a new host raises a `host`
  request as today); no inspection and no credential injection; the connection and pending
  limits of `gw:netstack/counters.go:30-32` apply; one record per connection.
- Negative tests: a host that is not allowed, a port other than 22, an address that was not
  given by the synthetic DNS, a blocked host in Open mode.
- Prove: the Go gateway command for `netstack`, `policy`, `proxy`.

### S3. Guest: the agent socket and its frames (boundary)

- Files: `g:proto/control.go` and `limits.go` (the next guest protocol number), new
  `g:run/sshagent.go` and `sshagent_test.go`, `g:run/env.go` (`SSH_AUTH_SOCK` for the agent
  and the person's shell), `g:proto/fuzz_test.go`, `k:Guest/ControlMessage.swift`,
  `kt:GuestFrameTests.swift`.
- Frames: guest to host `sshAgentRequest` (id, the raw agent message, at most 256 KiB);
  host to guest `sshAgentReply` (id, the raw reply or a failure).
- Do: the guest listens on `/run/aviary/ssh-agent.sock` (mode 0600, owned by the agent
  user), reads one length-prefixed agent message at a time, forwards only message types 11
  and 13 and answers `SSH_AGENT_FAILURE` (5) to every other type itself. At most 4 requests
  in flight; each waits at most 120 seconds.
- Negative tests: an over-long message, an unknown type, a length prefix larger than the
  bytes sent, a fifth request in flight, a reply with an unknown id.
- Prove: the Go guest command for `proto` and `run`; `swift test --filter AviaryKitTests`.

### S4. Daemon: the relay and the request (boundary)

- Files: new `d:Runs/RunSSHAgent.swift`, `d:Runs/Access/AccessRequests.swift` (the kind's
  cases beside `.root` at lines 152, 190, 228, 325, 334, 386),
  `d:Daemon/Service/AccessAnswers.swift` (beside line 196), `d:Runs/RunCoordinator.swift`
  (beside line 3334), `d:Runs/RunSession.swift`, tests in `d:Runs/Tests/AviaryRunsTests/`.
- Do: connect to the socket named by the daemon's own `SSH_AUTH_SOCK` (refuse a path that
  is not a socket owned by the user). A list request (11) is answered at once. A sign request
  (13) raises an access request of kind `ssh`; only an allow sends it to the Mac's agent.
  "Once" covers that one signature; "session" covers further signatures with the same key in
  this run. A deny answers `SSH_AGENT_FAILURE`. No key file is ever opened. No signature or
  key blob is logged; the log has the key's comment and fingerprint only.
- Negative tests: a sign request with a key the list did not hold, a sign after a deny, no
  agent on the Mac (a plain message: "No SSH agent is running on this Mac. Load a key with
  `ssh-add` and try again."), a second sign while the first waits (rule R-C4 bounds).
- Prove: `swift test --filter AviaryRunsTests`, `swift test --filter AviarydTests`.

### S5. App and CLI: the dialog text (builder)

- Files: `a:Features/Runs/AccessRequestSheet.swift` (the `.root` branches at lines 24, 32,
  45, 49, 87, 158 are the model), `a:Core/Sources/AccessRequestModel.swift`,
  `c:Run/AccessCommand.swift`, their tests (`AccessRequestRenderTests.swift`,
  `AccessRequestModelTests.swift`, `AccessCommandTests.swift`).
- Do: title "The agent asks to use your SSH key"; rows "Key" (the comment) and "Host";
  buttons Deny, Allow once, Allow for this session; help text "The key stays on this Mac.
  Aviary asks your SSH agent to sign for this connection."
- Prove: `swift test --filter AviaryAppCoreTests`, `swift test --filter AviaryCLITests`, the
  Xcode command for `AccessRequestRenderTests`.
- Screen for the owner: the dialog.

### S6. The guide (builder)

- Files: `d:Runs/AgentGuide.swift:134` and `AgentGuideTests.swift`.
- Do: for a guest of the new protocol, replace "Git over SSH has no key here. Use HTTPS
  remotes." with "Git over SSH works: each use of the person's key asks them first. The key
  is not in this VM." Older guests keep the old line.
- Prove: `swift test --filter AgentGuideTests`.

### S7. Scenario, records, review, gate (manager)

- Scenario `s-ssh-key` (new `RunSSHScenario.swift`): a test SSH server on the Mac side of
  the scenario with a throwaway key loaded into a throwaway agent (never the owner's);
  `git ls-remote` over SSH asked and allowed prints refs; denied fails; the VM's disk holds
  no private key (search for `PRIVATE KEY`).
- Records: the next amendment, the owner's test plan, the trace contract if a record kind
  was added, maps, handover. Independent review of S2, S3 and S4. Then the stage gate.

---

## 7. Group H: the run in herdr

Dropped by the owner on 15 December 2026 ("H ro dige anjam nade va hazfesh kon"). Nothing of
herdr was built: no spike SH-1, no herdr-app install, no mod. H1, H2 and H2b stay as plain CLI
commands (`aviary activity` and `aviary network` with `--run --json --follow`, `aviary ps
--json`), useful without herdr. The rest of this section is kept only as a record.

Decisions: `next-version-plan.md:785-807`. herdr-app is optional; the mod reads only through
the `aviary` CLI.

### SH-1. Spike (manager; approval point: the download)

1. Check free disk, then `brew install --cask herdr-app`.
2. Write a throwaway mod in `~/.config/herdr-app/mods/aviary-spike/main.js` that opens a tab
   and a right sidebar and refreshes once a second from `exec("aviary ps")`.
3. Record in `docs/spikes/sh1-herdr-mod.md`: whether a mod can make a sidebar, tabs and a
   terminal pane beside them; the fastest useful refresh; the cost of one `exec`; whether a
   long-running `exec` can stream lines; how a mod is installed and reloaded.
4. Remove the throwaway mod. Delete the installer from `~/Downloads` if one was left.
5. Write `docs/plans/herdr-plan.md` if the mod API differs from what H1 to H6 assume.

Result of SH-1: (to be filled)

### H1. `aviary activity --run <id> --json --follow` (builder)

The plan names this `aviary run events <id>`. `aviary run` takes the agent's command and has
no subcommands, so the events of one run are an option of the command that exists.

- Files: `c:Run/ActivityCommand.swift` (command `activity`, line 48; the shared options
  `AllAgentsFilters` at lines 8-22 with `--agent`, `--project`, `--json`; the JSON print at
  89-91), `c:Tests/AviaryCLITests/`.
- Do: add `--run <id>` (only this run's events, completion `.runIds` as
  `NetworkCommand.swift:235`) and `--follow` to `activity` itself, not to the shared group.
  `--follow` with `--json` prints one JSON object per line, oldest first, polls every second
  from the last event's cursor, flushes after each line, and ends when the run has ended and
  no event is left. `--follow` without `--json` or without `--run` is a usage error.
- Tests: a fake client with three pages gives three flushes in order and no duplicate id;
  the two usage errors.
- Prove: `swift test --filter AviaryCLITests`, `make cli-reference`, `make cli-reference-check`.

### H2. `aviary network --run <id> --json --follow` (builder)

- File: `c:Run/NetworkCommand.swift` (command `network`, line 9; JSON at lines 77-80) and its
  tests. Same rules as H1, one line per exchange.

### H2b. `aviary ps --json` (builder)

- File: `c:Run/PsCommand.swift` (it has no JSON output today) and its tests.
- Do: `--json` prints the list with `ListSupport.json`, one object per run: id, name, agent,
  project, state, started time, and the token counts the table shows.
- Prove: `swift test --filter AviaryCLITests`, `make cli-reference`, `make cli-reference-check`.

### H3. The mod (builder, text and JavaScript only) (spike)

- Files: new `a:Resources/herdr/aviary/main.js` and `README.md` beside it.
- Do: a `View` with `init`, `render`, `close`: the run's terminal in the middle by
  `aviary attach <id>`; a right sidebar with Environment, tokens and state from
  `aviary ps --json` (H2b); tabs Timeline and Network fed by H1 and H2. No network call, no file
  access outside the mod's folder, no `eval`. Every string from the CLI is escaped before it
  is shown.
- Prove: `node --check apps/Aviary/Resources/herdr/aviary/main.js`.

### H4. `aviary herdr install` (builder)

- Files: new `c:HerdrCommand.swift`, `c:AviaryCLI.swift` (register), tests.
- Do: copy the mod into `~/.config/herdr-app/mods/aviary/`. Never overwrite a file whose
  content differs from every version Aviary shipped (keep a list of SHA-256 values in the
  command); in that case print the path and stop with exit 1. `--dry-run` prints what would
  be copied. Tests use a temporary home, never the real one.
- Prove: `swift test --filter AviaryCLITests`, `make cli-reference`, `make cli-reference-check`.

### H5. Install documents (builder on a smaller model, text only; the manager places it)

- The optional dependency, the install command and the uninstall steps, as a text block the
  manager adds to the install document.

### H6. Records and gate (manager)

- Owner test plan section, maps, handover; a real look at the mod in herdr-app with a live
  run; screenshots for the owner.

---

## 8. Group G: gate, screenshots, release

### G1. Full gate on a quiet machine (manager)

- Close other heavy programs first; check `uptime` (load under 4) and free disk.
- Run, each under `scripts/timed.sh` through `scripts/test-wrap.sh`: `make test` (limit 60),
  `make lint` (10), `make test-xcode` (20), then with `AVIARY_ALLOW_VM=1` every scenario of
  groups V, K and S one at a time (45 each).
- `make lint` returned status 2 at gate A and nobody found out why. Before the gate: run
  `scripts/timed.sh 10 .build/test-logs/lint.log make lint`, read the log's last 40 lines,
  and record which of swift format, golangci-lint or `cli-reference-check` gave the status.
  Fix the cause; a lint failure is never waved through.
- A test that fails only under load is a defect: give it its own time limit or make it
  independent of load, then run the gate again.

### G2. Screenshots for the owner (manager)

- Install the build with `scripts/reinstall-preview.sh --from <app>` (keeps his data). Open
  every changed screen and take a picture: the access dialog for host, root and SSH key; the
  changes review as a file tree; the docked shell panel; the Containers tab; both Images
  tabs; the run page with a synced count and a conflict; the block list editor.
- Send the pictures and tell him what to check. No installer before his OK.

### G3. Release 0.2.0 (manager, only after the owner's OK)

- Owner decision (12 December 2026, replaces "release after K, S, H"): release 0.2.0 now, with
  what is built, a signed and notarized installer for iRaven to publish on the web. K, S and H
  follow and go out in the next version.

- Every repository touched has nothing uncommitted and nothing unpushed. Tag `v0.2.0`, push
  the tag, `make release` (signed with the Developer ID and notarized), raise `project.yml`
  to the next number, hand the image to the iRaven session with its path, size and SHA-256.

### G4. Stage G, the agent browser (not started)

Planned and approved on 19 December 2026: `docs/plans/agent-browser-plan.md`, tasks BR1 to BR12
in `docs/plans/agent-browser-tasks.md`. Built next, before group S (owner, 19 December 2026).

- Needs its own plan (`docs/plans/agent-browser-plan.md`) after spikes SG-1 and SG-2, and
  the owner's approval (`next-version-plan.md:898-919`).

## 7b. Group M: a macOS VM for a desktop app such as Claude (owner, 14 December 2026)

The owner asked to run the Claude desktop app, with its full graphics, inside an Aviary VM, and
approved in words a spike and then a plan. Order: after H.

- Why a macOS guest: Aviary's VMs are Linux, and the Claude desktop app has no Linux build.
  Virtualization.framework runs a macOS guest with graphics on Apple silicon.
- SM-1 (spike, manager): get a macOS restore image (about 15 GB, approved by the owner on 14
  December 2026; check free disk first, ADR 0007), install it in a VM, show it in a window, send
  its network through the gateway, install the Claude app and sign in by hand. Measure disk, boot
  time and memory. Record the result in `docs/spikes/`.
- Known limits: the window shows the whole macOS desktop, not one app; Apple's licence allows
  two macOS VMs per Mac; each VM takes about 40 to 60 GB.
- After the spike: its own plan (`docs/plans/macos-vm-plan.md`) and the owner's approval before
  any build.

## 7c. Group D: Claude Desktop sessions in a run over SSH (owner, 15 December 2026)

Full plan: `docs/plans/desktop-ssh-plan.md`. The lines below are the summary.

The owner chose the SSH route of `docs/research/claude-desktop-ssh.md` over group M for the
Claude desktop app: Desktop stays on the Mac, and Claude Code, every tool call and every network
request run in the run's VM, through the gateway. Order: after this group is decided by its
spike; S and G keep their places.

- SD-1 (spike, manager, needs the owner at Desktop): in a run with `openssh-server` installed by
  hand (stage R) and a hand-made vsock `ProxyCommand`, connect Desktop. Record: the hosts the
  remote install and sign-in use; whether Desktop skips its remote sign-in when Claude Code in
  the VM is already signed in with Aviary's placeholder token; where the real sign-in is
  written. If Desktop always writes the real sign-in, stop and ask the owner (option A or C of
  the research note).
- D1: guest: a new vsock port (next free after the ports in `guest/linux/internal/proto/limits.go`);
  `aviary-guest` starts `sshd -i` as `agent` per connection, key login only, with `sftp-server`.
  Image: `openssh-server` back in the base image, the service masked.
- D2: daemon and CLI: `aviary ssh-proxy <run>` joins stdin and stdout to that port; a per-run key
  pair under the run's folder, the public half in `agent`'s `authorized_keys`.
- D3: `aviary ssh-config <run>` prints the `Host aviary-<run>` entry; the app shows a "Open in
  Claude Desktop" line with the host name to copy.
- D4: the gateway allowlist entries SD-1 found; the placeholder sign-in in the VM, as for
  Aviary's own Claude runs.
- D5: scenario `d-desktop-ssh`: `ssh -F <generated config> aviary-<run> true`, SFTP put and get,
  no TCP port opened on the Mac, and the run end removes `~/.claude/remote/`.
- D6: docs, owner test plan (the Desktop part is by hand), amendment for sshd in the image.

## 9. Open questions for the owner

1. V6 needs his `codex login` on this Mac. Without it the Codex scenario is skipped.
2. SK-2: the cache helper may need one new Go module (an approval-point download). Approved by the owner on 14 December 2026.
3. SH-1 installs herdr-app with Homebrew (an approval-point download). Approved by the owner on 14 December 2026.
