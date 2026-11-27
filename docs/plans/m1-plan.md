# Aviary M1 build plan

Date: 20 November 2026. Status: accepted by the owner's answers of 20 November 2026; offline tasks may start; every download and VM boot still waits for its approval point (section 7). Nothing in it is built.

The specification text referred to as `spec.txt` is made with `pdftotext -layout docs/agentbox-build-specification-r2.pdf` (handover, section 4). "L" means a line of that text. Spec section and test IDs are the specification's; names follow ADR 0001. Builders follow `docs/plans/builder-rules.md`.

Two facts were checked on the development Mac while writing this plan (read only):

- The spike 1 cache `~/Library/Caches/aviary-spikes/` no longer exists. The handover (section 1) still lists it with 4.3 GB, including `base-hvc0.raw` that spike 2 planned to reuse. M1 therefore has no local copy of the Ubuntu image, and spike 2 needs a fresh download too.
- The Go module cache holds only `golang.org/x/sys` v0.50.0, `golang.org/x/text` v0.44.0 and `spf13` modules. The gVisor modules of spike 1 are gone. Every Go dependency M1 adds is a download. `GOPROXY` is `https://proxy.golang.org,direct`. Free disk was 20 GiB.

## 1. Rulings

Design choices inside what the specification or an accepted decision already allows. The managing session confirmed R1 to R10 on 20 November 2026.

| # | Ruling | Basis |
|---|---|---|
| R1 | Control message JSON uses camelCase field names taken from the words of spec 14.3. The contract between Swift and Go is a set of golden fixtures in `tests/fixtures/vsock/` that both sides must pass. | Spec 14.3 (L6195-6208) names messages and fields, not their encoding |
| R2 | `make test` never boots a VM. VM tests live in an entitled executable `aviary-integration` run by `make test-integration`, which refuses to start unless `AVIARY_ALLOW_VM=1` is set. | Spec 17.1 integration level (L6852-6857); owner's approval rule |
| R3 | Unit tests use temporary folders only. Integration runs use `~/Library/Caches/aviary-m1/` as data root and configuration root. Every acceptance ends with `test ! -e ~/.aviary && test ! -e "$HOME/Library/Application Support/Aviary"`. | Handover section 14; this brief |
| R4 | One `aviaryd` per data folder, held by an advisory lock file in the data folder. Spec is silent. | Spec 6.4 assumes one daemon (L2537-2538) |
| R5 | In M1 a project id is the folder name of its Project file under `~/.aviary/projects/`. M1 creates no `projects` rows; project creation is M2. | Spec 13.1 (L5150-5152); M0 plan Q13 |
| R6 | The base build runs in two halves: cloud-init installs packages, the agent and `aviary-guest`; then the host takes over over vsock for the agent's verify command, `collectManifest`, `cleanImage` and `poweroff`. Base and Golden builds share one driver. | Spec 8.3 steps 5 to 9 (L3253-3263) end with the 8.4 cleanup and a manifest; 14.3 (L6206-6208) gives those as build messages |
| R7 | A run VM booted in M1 gets a network device on a socket pair whose other end `aviaryd` holds and drains. The VM has no network until M3. MC-5 holds. | Spec 8.2 network row (L3204-3209), MC-5 (L2593-2595) |
| R8 | The image key is computed over the effective image values with defaults applied, so writing a default explicitly does not rebuild. Spec is silent on defaults. | Spec 8.4 step 1 (L3291-3295) |
| R9 | A build log is the console lines plus every step's output, with timestamps, in one file under `images/.building/<build-id>/` while the build runs and one blob (`image_builds.logBlob`) when it ends. | Spec 8.2 console row (L3216-3217), 8.4 step 5 (L3315-3322), 13.10 (L5803-5807) |
| R10 | Integration images use a guest built with the Go build tag `aviary_health`, which adds the checksum health loop of B14. Product images never carry it. | Amendment B14 ("verify in") |

### Rulings of the managing session on the questions of section 8 (20 November 2026)

Questions where the specification is silent or an accepted decision already settles the matter. The proposals of the draft's section 8 are accepted as written unless a note says otherwise; section 8 now records each answer in short. Rulings R1 to R10 above are confirmed.

| Question | Ruling |
|---|---|
| Q2, where VMs run without XPC | (b): a foreground build mode in `aviaryd`, started by `aviary image build`; `status`, `list` and `logs` read the database read-only. M2 moves the calls behind XPC. |
| Q3, vsock ports | Control 1020, terminal 1021, events 1022, bulk 1023; one host connection per channel at a time; heartbeat is a control message. Recorded in amendment A1. |
| Q6, base image contents | No `mise`. Managed settings stay minimal until spike 3 has run. |
| Q7, free disk | Check before each approval point. The 13 GB threshold of ADR 0007 is not lowered. |
| Q8, v1 form of GI-1 | Accepted; the case is recorded as "v1 form" in the traceability file. |
| Q9, timeouts for builds | As B18 for runs: no boot or heartbeat timeout fails a build on its own; the step timeout still does. |
| Q10, metrics | Amendment C2 wins over spec 16.2: guest metrics are not in M1. The heartbeat stays. |
| Q12, guest version | Accepted. |
| Q13, id formats | Accepted. |
| Q15, build cut by a daemon death | Stored as `failed` with the reason; `interrupted` stays unused until M2. |
| Q17, smaller points | Accepted; each is marked "Spec is silent:" in the code where it applies. |

Decided by the owner on 20 November 2026: Q1 is (b), a first `av-netstack` on the socket pair with a relay that exists only in Debug builds; no NAT attachment. The gVisor modules join approval point D1.

Q4 is (a): the signed `SHA256SUMS` is checked with `github.com/ProtonMail/go-crypto` ([ADR 0008](../adr/0008-openpgp-library.md)), the image comes from a dated release folder pinned in the app, and the owner confirms the key fingerprint against Ubuntu's own page before D1.

Q5: the owner chose Claude Code's native installer over `npm install -g`. This differs from spec 12.1 and 12.3 and is amendment B20. The version is pinned on the day B2 is approved and the downloaded binary is checked against a SHA-256 written into the template in the same commit. The installer's address, its checksum source and the download host for the build rules are read from the official documentation before B2, not from memory. Node.js 22 stays in the base image, because spec 8.3 step 5 lists it apart from the agent; tasks 10 and 30 and approval point B2 change accordingly (no npm registry for the agent).

Q11: the owner keeps Rosetta in v1. `image.rosetta` gets no gate row (task 5); task 6 builds the Rosetta share of spec 8.2 and task 31 tests it. Rosetta is already installed on the development Mac (`/Library/Apple/usr/libexec/oah/RosettaLinux` exists, checked 20 November 2026), so no download is needed. The task table, section 2 and section 7 follow this.

Q14: the owner keeps `images.autoRebuild` on by default and ungated, as M0 built it (review finding L7 is closed as correct). The managing session's reading for v1, where the file watcher is deferred: with the key true, an image whose key no longer matches or that is past `maxAgeDays` is rebuilt at its next use (M2) instead of on the file change; with the key false it is only marked Outdated. Task 5 adds no gate row for it.

Q16: the owner accepts the proposal. In M1 the image builder runs without a sandbox, in Debug builds only; `imagebuilder.sb` comes with the other profiles in M3. This is an open gap until then.

No question of section 8 is open.

### Later rulings of the managing session (20 November 2026, under the standing go-ahead in `.claude/rules/project.md`)

- **Rosetta in build VMs.** MC-2 is read strictly: a build VM gets no file system device, so it gets no Rosetta share. Only VMs booted from a finished image get it. A build step that needs to run an x86-64 binary fails in v1; this is a known limit, recorded in the owner's test plan.
- **The Ubuntu key fingerprint.** The owner is away, so the step "the owner confirms the fingerprint before D1" changes: the managing session reads the fingerprint from Ubuntu's own HTTPS page and compares it with the key fetched from the keyserver; task 24 stops if they differ. The fingerprint and both sources go into ADR 0008 and into the owner's test plan, where the owner confirms it afterwards.
- **Q16 reading.** "Debug builds only" means a Release build refuses to start the image builder. Confirmed.
- **The npm registry in build rules** (spec 8.3 step 4) is decided with the build network policy in M3.
- **Approval points.** Under the standing go-ahead the managing session passes D1, B1, B2, B3 and B4 itself, after checking free disk against ADR 0007 and that the load average is below the CPU count before any VM boot.

- **Health reports** (R10, found while building tasks 2 and 11). The checksum health loop of the integration guest writes its reports to the console only. The events channel keeps its M1 set (`stepOutput`); the integration runner reads the console log for a health report.
- **The guest's path** is `/usr/local/libexec/aviary-guest` (spec 8.3 step 6) in the unit file, the seed and the health list.
- **`validate()` needs the virtualization entitlement**, so the cases where the framework accepts a configuration run in the entitled integration runner (task 20), not in `make test`.

- **The manifest on the wire** carries each package's architecture and each setuid file's mode (found while building task 17). The guest protocol number stays 1: no guest and no image has shipped, so there is no earlier form to accept under B13. From the first released build on, any change to a message raises the number.
- **An earlier version with the same image key** is made current again when its folder still exists (spec 8.4 step 1), including a version in state `superseded`.
- **One sender of `poweroff`**: `VMManager.stop`. A guest that stopped before it was asked, or that had to be stopped by force, fails the build at step `poweroff`, because nothing shows its disk is complete.

### Rulings and pins of 27 November 2026 (approval points B1 to B3)

- **The load rule.** The owner's own apps keep the 1-minute load near 11 on this Mac, above its 8 CPUs, so the runner's load rule refused every boot. With `AVIARY_LOAD_WARN_ONLY=1` the runner still reads the load and records it with each guard reading (`loadChecked=false`), but does not refuse a boot. Free disk is always checked. A run made with the variable is "measured under load": its timings are not the timings of a quiet Mac. Without the variable the rule is unchanged.
- **Stale helpers.** `make integration-build` now builds the Go helpers first. The first B2 run used an image builder built before the pin and failed at the seed step.
- **Claude Code pin.** Version `2.1.332`, read from `<base>/latest`; linux-arm64 SHA-256 `50c305fcb8912851ce774429131d94ed6f84edbe3d8d0ed7a59dade5d893acc0` (385475840 bytes), from that version's `manifest.json` after `gpg` reported a good signature by the key with fingerprint `31DD DE24 DDFA B679 F42D 7BD2 BAA9 29FF 1A7E CACE`. The same version is in `apps/Aviary/Resources/agents/claude-code.json`; a test compares the two files.
- **`gi1.yaml` pins.** Lua `https://www.lua.org/ftp/lua-5.4.9.tar.gz`, SHA-256 `2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6` (from `www.lua.org/ftp`); shfmt `v3.14.1`, file `shfmt_v3.14.1_linux_arm64`, SHA-256 `5f2db09dae91fca848f7adbdd014632e921a383863a2ad7e0450ad3aba0c6489` (from the release's asset digest). Each file was downloaded once and hashed; both matched.

Faults the real boots showed, each fixed with a test:

- **The guest started before `/tmp` was emptied.** `systemd-tmpfiles-setup` empties `/tmp` during boot. The guest's first action, growing the root disk, used a folder there that vanished under it. The unit now starts after `systemd-tmpfiles-setup.service`.
- **Step scripts with Windows line ends.** The runner encoded its probe program in base64 with 76-character lines, and the encoder ended each line with CR LF, which `base64 -d` in the guest refuses. The runner now ends lines with LF.
- **No network in a VM cloned from the base image.** cloud-init wrote a netplan file bound to the MAC address of the base build VM. A clone has another address, so nothing configured its interface and `apt-get` could not resolve a name. The base build now replaces that file with `/etc/netplan/60-aviary.yaml`, which matches `en*` by name with DHCP for IPv4.
- **The first step can come before DHCP answers.** The host sends the first step about two seconds after boot. On `configureBuild` the guest now waits up to 20 seconds for a default route before it answers `ready`. With no route it logs that and goes on, so a build with no network step still succeeds and one that needs the network fails at its step with the real reason in the build log.
- **The Rosetta share was not seen in the guest.** The guest looked for the share's tag in sysfs. Linux lists that tag only from 6.9, and Ubuntu 24.04 runs 6.8. The guest now tells three cases apart: no virtiofs device, a device tagged `rosetta`, and a device with no readable tag. With no readable tag it tries the mount; a failed mount then means "not present" and is no error. The probe script of the runner does the same.

Results of the real runs (27 November 2026, all with `AVIARY_LOAD_WARN_ONLY=1`, load 2.9 to 9.6 on 8 CPUs):

| Task | Result |
|---|---|
| 29, B1 | Passed. Hello 7.3 s after the start of the smoke VM |
| 30, B2 | Passed. Base image in 109 s (target 600 s), 2,650,738,688 bytes (target 8 GB); Claude Code 2.1.332 with the pinned SHA-256 |
| 31, B3 | Passed on the fourth run, 13 of 13 scenarios. Hello from a clone 3.2 to 4.0 s (target 10 s); GI-1 build 74 s; rebuild after one apt package 73 s (target 180 s) |
| 32, B4 | Not run (optional) |

Open after these runs: hashing a sealed disk takes about 50 s in a Debug build, most of a small project build; no timing was taken on a quiet Mac.

### Pin sources, read from the official pages on 20 November 2026

Read by the managing session through a page fetch; each value is checked again by the task that uses it, against the live source.

| What | Value | Source |
|---|---|---|
| Ubuntu cloud image signing key | `UEC Image Automatic Signing Key <cdimage@ubuntu.com>`, RSA 4096, 2009, fingerprint `D2EB 4462 6FDD C30B 513D 5BB7 1A5D 6C4C 7DB8 7C81` | `https://wiki.ubuntu.com/SecurityTeam/FAQ` (the page text was summarised by the fetch, so task 24 compares the fetched key's fingerprint with this value and with the key's own self-signature, and the owner confirms it in the test plan) |
| Ubuntu 24.04 arm64 image | folder `release-20261017` under `https://cloud-images.ubuntu.com/releases/noble/`, file `ubuntu-24.04-server-cloudimg-arm64.img` (listed as 588M), with `SHA256SUMS` and `SHA256SUMS.gpg`; SHA-256 `50e24e1fb79e89116e939d90aa7738f7af48c442fa1bc2510131e0b39c50348e` | the folder's `SHA256SUMS` |
| Node.js 22 | `node-v22.23.5-linux-arm64.tar.xz`, SHA-256 `2babb9eb5264860d540849f4b064a6fbdebcdc323657d9d382ce23d313fd5e09` | `https://nodejs.org/dist/latest-v22.x/SHASUMS256.txt` |
| Claude Code, native | release base `https://downloads.claude.ai/claude-code-releases`; `<base>/latest` names the version; `<base>/<version>/manifest.json` holds a SHA-256 per platform; the binary is `<base>/<version>/linux-arm64/claude`; the manifest is signed (`manifest.json.sig`) with the key at `https://downloads.claude.ai/keys/claude-code.asc`, fingerprint `31DD DE24 DDFA B679 F42D 7BD2 BAA9 29FF 1A7E CACE` | `https://code.claude.com/docs/en/setup` and the install script it names |

Rulings that follow from these (amendment B20 in practice):

- The base image takes the native Claude Code binary straight from the release base at the pinned version, checks it against the SHA-256 pinned in the seed values, and installs it as `/usr/local/bin/claude`, owned by root. It does not run the upstream install script inside the guest: that script installs into a user's home folder and takes its checksum from the same host as the binary, while a pinned digest in the app is stronger and repeatable. The managing session reads the version from `<base>/latest` and the digest from that version's `manifest.json` when B2 starts, and checks the manifest's signature against the fingerprint above on the Mac before writing the pin.
- The image builder's download uses the `releases/noble/release-20261017/` folder and the file name above; the names in the spike 1 script (`noble/current`, `noble-server-cloudimg-arm64.img`) are not used.
- The build VM's network needs these hosts in M1: `ports.ubuntu.com`, `nodejs.org`, `downloads.claude.ai`. The npm registry is not needed.

## 2. What M1 contains, and what v1 trims

Per amendment C2, M1 is "Linux VM and images: image builder, the Claude Code base image, project images, VM manager, the Linux guest agent with the vsock direction of A1", spec 8.1 to 8.8. Spec 16.2 (L6645-6666) lists:

- `avx-imagebuilder`: download, signature and checksum check, qcow2 to RAW, cloud-init seed.
- Base images: the build of 8.3 for one agent, its manifest and status.
- Golden Images: the image key, the build queue, build VMs with no share, `provisionStep`, verify, clean, seal, activate, the manifest, the statuses of 8.6 and retention.
- `VMManager`: configuration from an image version, including the Rosetta share of 8.2 when `image.rosetta` is true (Q11), disk clone, start, stop, console log, vsock (A1 turns the spec's listener into a connector).
- Linux `aviary-guest`: systemd unit, `hello`, heartbeat, build steps. Guest metrics are not in M1 (C2 wins over 16.2, Q10).
- `aviary image status | build | logs | list`.
- Done when: a base image builds in at most 10 minutes; a project configuration with packages, a runtime and a tool builds a Golden Image (v1 form: Q8); a failed step leaves the previous version current; a clone of the image boots and says hello within 10 seconds; stopping deletes the clone; and suite 17.6 passes for building, invalidation and failure.

Controls M1 must close (C2 rule: "each mandatory control is closed by the step that builds its feature"):

- MC-2 for build VMs: no share (L2578-2582, 8.2 L3198-3202). Checked on the built configuration object (L3234-3236).
- MC-5: one network device, a file-handle attachment (L2593-2595), for runs and builds. A build VM's device goes to the first `av-netstack`, whose relay exists only in Debug builds (Q1). No build of Aviary contains a NAT attachment.
- 7.7, the `aviaryd` vsock handler: frames up to 1 MiB, strict schema, unknown types rejected, per-run rate limits (L2893-2896).
- A1: `aviary-guest` listens on ports below 1024, `aviaryd` connects in, and a security test shows an unprivileged guest process cannot open or serve a channel.

What M1 does not contain:

| Left out | Reference |
|---|---|
| Warm VMs, `prepareWarmVM`, `WarmPool`; `vm.warm.linux` stays 0 | ADR 0006 Images row; amendments part E; spec 8.9 (L3560-3570); TODO-15 (L7761-7768) |
| macOS guest: `MacConfig`, `SlotScheduler`, the wizard, `brew` packages, `aux.img` | ADR 0006 Guest system row; spec 8.10 (L3573-3628); M10 |
| Agents other than Claude Code; the Agent configuration level | ADR 0006 Agents row |
| Custom base images (`kind: BaseImage`, `image.base` other than `ubuntu-24.04`); GI-2 | ADR 0006 Images row; M0 version gate rows `kind-baseimage`, `image-base` |
| Typed image sections `runtimes`, `tools`, `users`, `env`, `files`; the bulk channel for `image.files` | ADR 0006 Images row; M0 gate rows `image-runtimes` to `image-files` |
| Weekly automatic base rebuilds; version pins (`run.image.version`, `--image v<n>`); concurrent builds | ADR 0006 Images row; spec 8.3 (L3274-3276) |
| Saved machine state | Spec 8.7 (L3492-3497); OD-5 (L7825-7830) |
| The share, `configureRun`, `startAgent`, the terminal channel, saved agent state | Amendment C2 (M2) |
| Build network policy, the run CA, recording build traffic, `av-proxy`, `av-injector` | Amendment C2 (M3); spec 8.4 step 4 (L3311-3314) |
| Guest sensor, audit rules, hooks, `aviary-hook`, `sensorState` | ADR 0006 Record row |
| The XPC service and `SMAppService` registration (Q2) | Amendment C2 (M2) |
| Guest metrics of spec 8.12 | Amendment C2; Q10 |
| The sandbox profile `imagebuilder.sb`. In M1 the image builder runs without a sandbox, in Debug builds only. This is an open gap until M3 (Q16) | Amendment C2 (M3); spec 6.1 (L2451-2453) |
| Image screens, Builds tab, Virtual Machines page | ADR 0006 Screens row |
| Sleep and wake pausing | ADR 0007 consequences (M2) |
| The file watcher that would start a rebuild on a file change | ADR 0006 Configuration row; Q14 |
| Developer ID signing, notarization; M1 signs ad hoc | Amendment C2 (M11) |

## 3. What spike 1 found that M1 carries over

| Finding | Where M1 uses it |
|---|---|
| B14: root disk caching `cached`, synchronization `fsync`, balloon kept | Task 6 sets them; task 6's inspection refuses any other value; every integration boot logs them |
| B14: checksum health loop on loaded system files | R10, task 11 (`aviary_health`), task 20 fails a scenario on a mismatch, an "Illegal instruction" or a kernel Oops |
| B15: `console=hvc0` on the kernel command line; `serial-getty@hvc0.service` masked | Task 10 (base seed), task 30 checks both in the built image |
| B16: helper death is learned from the process, not the framework callback; the parent closes its copy of the helper's socket end | Task 8 |
| B18: a saturated Mac looks like a hung guest; no boot or heartbeat timeout ends a VM on its own; exact timeouts measured in M1 | Tasks 13, 16, 17 (Q9); task 20 refuses to boot when the load average is above the CPU count; tasks 31 and 32 measure |
| Boot times on a quiet Mac: 9.5 to 12.1 s for a first boot of the stock image with cloud-init, 7.5 to 9.1 s for a second boot, about 2 to 3 s of that before the kernel | The "hello within 10 s" of 16.2 is tight; task 31 measures it on the built image with cloud-init disabled |
| Socket pair buffers: 1 MiB send, 4 MiB receive on both ends (followed, not tested) | Task 6 |
| Ad hoc signing with `com.apple.security.virtualization` boots a VM | `aviaryd` already has the entitlement (`packaging/aviaryd.entitlements`); task 1 signs `aviary-integration` the same way |
| Ubuntu key fingerprint `D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81` was written from memory | Q4: the product carries the key; the owner confirms its fingerprint against Ubuntu's own page before D1 |
| The spike converted with `qemu-img` and built the seed with `hdiutil`; the Go packages of 15.2 were never tried | Task 25 is the first use of `go-qcow2reader` and `iso9660`; risk listed in section 9 |
| A guest's first `poweroff` with the network up did not finish (not investigated) | Task 16 forces `stop()` 10 s after asking (spec 8.8 step 10, L3555-3557) |

## 4. Repository layout added by M1

Folders marked "added" are not in spec 15.3 (L6414-6513).

```
daemon/aviaryd/
  Daemon/              added: SwiftPM executable `aviaryd` (main.swift moves here from daemon/aviaryd/)
  Images/              SwiftPM target AviaryImages: ImageKey, StepFormat, Manifest, ImageStatus,
                       Retention, ImageStore, BuildQueue, BuildDriver, BuildLog, BaseImages,
                       AgentDefinition
  VM/                  SwiftPM target AviaryVM: VMManager, VMDriver, LinuxConfig, ConfigInspection,
                       NetworkSocketPair, DiskOps, FreeSpace, DiskWatch, MemoryBudget
  Gateway/             SwiftPM target AviaryGateway: HelperSupervisor (the rest is M3)
  Telemetry/           SwiftPM target AviaryTelemetry: GuestChannels (spec "VsockServer"), EventIngest,
                       Heartbeat, RateLimit
  Storage/             existing; gains ImageQueries, VMQueries, VMIDAllocator
shared/AviaryKit/Sources/AviaryKit/Guest/   Frame, GuestPorts, ControlMessage, EventMessage
cli/aviary/            ImageCommand.swift, ImageBuildCommand.swift
guest/linux/
  cmd/aviary-guest/    main
  cmd/aviary-a1probe/  added: test-only (build tag aviary_test), for the A1 test
  internal/            proto, vsock, agent, provision, manifest, clean, disk, health, rosetta
  packaging/           added: aviary-guest.service
imagebuilder/
  cmd/avx-imagebuilder/
  internal/            fetch, netcheck, sums, verify, qcow, seed
  templates/           base-user-data.tmpl, meta-data.tmpl
  keys/                added: the Ubuntu cloud image signing key (task 24)
gateway/cmd/av-netstack/   first cut with the Debug-only relay (Q1, task 27)
apps/Aviary/Resources/agents/claude-code.json
tests/integration/runner/  added: SwiftPM executable `aviary-integration`
tests/fixtures/vsock/  tests/fixtures/images/
```

Bundle additions (spec 15.4, L6517-6530, with B19): `Contents/Helpers/avx-imagebuilder`, `Contents/Resources/guest/aviary-guest-linux-arm64`, `Contents/Resources/cloud-init/`.

Target dependencies: AviaryTelemetry, AviaryGateway on AviaryKit; AviaryVM on AviaryKit, AviaryStorage, AviaryTelemetry, AviaryGateway; AviaryImages on AviaryVM, AviaryConfig, AviaryStorage; `aviaryd` and `aviary-integration` on AviaryImages.

Conventions: those of the M0 plan (section 2) and spec 15.7 (L6577-6588). `VMManager`, `BuildQueue` are actors (L6578-6579). Go: no cgo, `-trimpath`, fuzz tests for every parser (L6582). Go is `/opt/homebrew/bin/go` with `GOTOOLCHAIN=local`. Nothing uses Docker.

File ownership: only tasks 1, 21 and 28 edit the `Makefile`; only task 1 edits `Package.swift` and `project.yml`; only task 24 edits `go.mod` and `go.sum`; no task edits `VersionGate.swift` or `V1Defaults.swift` in M1 (Q11, Q14); tasks 14 and 19 each add one line to `cli/aviary/AviaryCLI.swift` in different groups.

## 5. Task table

"Follows" names the questions of section 8 whose answers the task carries out; none of them blocks any more. "Builder": strong is the stronger builder model, for subtle or security-relevant work; standard is the cheaper one, for mechanical work. Tasks 29 to 32 boot VMs, which builder rules forbid, so the managing session runs them and sends faults back to the owning task.

| ID | Title | Network | Builder | Depends on | Group | Follows |
|---|---|---|---|---|---|---|
| 1 | M1 skeleton: targets, bundle, Makefile | offline | standard | M0 | G0 | Q2 |
| 2 | vsock frames and control messages, Swift, with fixtures | offline | strong | 1 | G1 | Q3, Q10 |
| 3 | Image key, step format and manifest | offline | strong | 1 | G1 | Q12 |
| 4 | Storage: image, build and VM records, data folder | offline | standard | 1 | G1 | Q13 |
| 5 | Image status and retention | offline | strong | 1 | G1 | Q14 |
| 6 | Linux VM configuration and its inspection | offline | strong | 1 | G1 | Q11 |
| 7 | Disk operations and free space | offline | standard | 1 | G1 | |
| 8 | Helper supervisor | offline | strong | 1 | G1 | |
| 9 | Image builder: download and checksum | offline | strong | 1 | G1 | Q4 |
| 10 | Base seed template and agent definition | offline | strong | 1 | G1 | Q5, Q6 |
| 11 | Guest: manifest, clean, disk grow, health, Rosetta, unit | offline | standard | 1 | G1 | Q11 |
| 12 | vsock frames and control messages, Go | offline | standard | 2 | G2 | |
| 13 | Host guest channels (A1 direction) | offline | strong | 2 | G2 | Q3, Q9 |
| 14 | CLI `aviary image status, list, logs` | offline | standard | 4, 5 | G2 | Q2 |
| 15 | Guest core: session, provisioning, events | offline | strong | 11, 12 | G3 | |
| 16 | VMManager | offline | strong | 4, 6, 7, 8, 13 | G3 | Q9 |
| 17 | Golden Image build driver and queue | offline | strong | 3, 4, 5, 16 | G4 | Q8, Q15 |
| 18 | Base image build | offline | strong | 9, 10, 17 | G5 | Q5, Q16 |
| 19 | `aviaryd` foreground mode and `aviary image build` | offline | standard | 14, 17, 18 | G6 | Q2 |
| 20 | Integration runner and scenarios | offline | standard | 16, 17, 18 | G6 | Q11 |
| 21 | Release build network guard | offline | standard | 6 | G5 | Q1 |
| 22 | Independent review: vsock protocol, both sides | offline | strong | 2, 12, 13, 15 | G6 | |
| 23 | Independent review: build and VM failure paths | offline | strong | 16, 17, 18 | G7 | |
| 24 | Fetch and pin Go modules and the Ubuntu key | download D1 | standard | 1 to 23 merged | G8 | Q1, Q4 |
| 25 | Image builder: signature, qcow2 to RAW, seed ISO | needs D1 | strong | 9, 10, 24 | G9 | |
| 26 | Guest vsock listener and A1 probe | needs D1 | strong | 15, 24 | G9 | Q3 |
| 27 | Build network for development | needs D1 | strong | 8, 16, 24 | G9 | Q1 |
| 28 | M1 gate and traceability | needs D1 | standard | all above | G10 | |
| 29 | Smoke boots | boots B1 | manager | 28 | G11 | |
| 30 | Base image build on the Mac | boots B2 | manager | 29 | G12 | Q5, Q6, Q7 |
| 31 | VM and Golden Image suite on the Mac | boots B3 | manager | 30 | G13 | Q8, Q11 |
| 32 | Boot timing under load (optional) | boots B4 | manager | 31 | G14 | Q9 |

Count: 32 tasks. 23 are offline and need nothing from the network (tasks 1 to 23). 9 need the owner's approval: task 24 downloads; tasks 25 to 28 use no network themselves but need what task 24 fetched; tasks 29 to 32 boot VMs, and 29 and 30 also download.

Parallel groups. Tasks in one group write disjoint files:

- G0: 1. G1: 2, 3, 4, 5, 6, 7, 8, 9, 10, 11. G2: 12, 13, 14. G3: 15, 16. G4: 17. G5: 18, 21. G6: 19, 20, 22. G7: 23.
- G8: 24 alone (edits every `go.mod`). G9: 25, 26, 27. G10: 28. G11 to G14: one each, in order.

After each group the managing session runs `make build && make test && make lint && make schemas`, greps for `agentbox`, `ab-` and long dashes, and checks that the two real-home folders do not exist (handover section 14).

## 6. Tasks

Every task also reads section 1 and 4 of this plan, ADR 0001, ADR 0006, and spec 15.7 (L6577-6588). Every acceptance list implicitly ends with `make lint` clean for the task's files and the R3 check.

### Task 1. M1 skeleton: targets, bundle, Makefile

- Network: offline. Builder: standard.
- Goal: the targets and build steps of section 4, so later tasks only add files.
- Read: spec 15.3 (L6414-6513), 15.4 (L6517-6530), 15.5 (L6533-6550), 15.6 (L6561-6575); amendment B19; the M0 `Package.swift`, `project.yml`, `Makefile`; the Q2 ruling (a foreground build mode in `aviaryd`).
- Creates: in `Package.swift`, library targets AviaryTelemetry, AviaryGateway, AviaryVM, AviaryImages, executable targets `aviaryd` (path `daemon/aviaryd/Daemon`, `main.swift` moved there) and `aviary-integration` (path `tests/integration/runner`), a test target beside each library, one placeholder source and one Swift Testing test each. In `project.yml`, the `aviaryd` target's sources become `daemon/aviaryd/Daemon` with the new package products; the app copies `avx-imagebuilder` to `Contents/Helpers`, the Linux guest to `Contents/Resources/guest/aviary-guest-linux-arm64`, and `imagebuilder/templates/` to `Contents/Resources/cloud-init/`. In the `Makefile`: `build-go` stamps the app version into the guest with `-ldflags -X` and also builds `aviary-guest-health` with tag `aviary_health`; `integration-build` builds `aviary-integration` and signs it ad hoc with `packaging/aviaryd.entitlements`; `test-integration` refuses unless `AVIARY_ALLOW_VM=1` and runs `aviary-integration $(SCENARIO)`. Empty Go package folders of section 4 with `.gitkeep`; `tests/fixtures/vsock/`, `tests/fixtures/images/`.
- Acceptance: `make build && make test && make lint && make schemas`; `make integration-build && codesign -d --entitlements - "$(swift build --show-bin-path)/aviary-integration" 2>&1 | grep -q com.apple.security.virtualization`; `ls .build/xcode/Build/Products/Debug/Aviary.app/Contents/Helpers/avx-imagebuilder .build/xcode/Build/Products/Debug/Aviary.app/Contents/Resources/guest/aviary-guest-linux-arm64`; `! make test-integration SCENARIO=boot-hello` (the refusal); the name grep of M0 task 1 finds nothing.
- Spec tests: none.

### Task 2. vsock frames and control messages, Swift, with fixtures

- Network: offline. Builder: strong. Follows Q3 (ports) and Q10 (no guest metrics).
- Goal: the wire format of spec 14.3 for the M1 message set, hardened as 7.7 asks, and the fixtures that bind the Go side.
- Read: spec 14.3 (L6160-6217), 7.7 vsock row (L2893-2896), 6.2 B1 (L2481-2483), 11.4 heartbeat (L4803-4806), 8.4 steps 5 to 7 (L3315-3330), 8.6 manifest (L3414-3437), 14.5 build VM (L6302-6305); amendments A1 and B13 (guest protocol number).
- Creates in `shared/AviaryKit/Sources/AviaryKit/Guest/`: `Frame.swift` (4-byte big-endian length, 1-byte type, payload at most 1 MiB; an incremental decoder that never holds more than one frame; oversize and short frames are errors), `GuestPorts.swift` (control 1020, terminal 1021, events 1022, bulk 1023; A1 and Q3), `ControlMessage.swift` (guest to host: `hello` with protocol number, guest version, OS, boot time, image id; `ready`, `status`, `heartbeat` (sequence, time), `stepResult` (index, exit code, duration), `manifest` (packages, runtime versions, setuid files); host to guest for build VMs: `configureBuild` (build id, CA certificate, environment), `provisionStep` (index, name, script, timeout), `collectManifest`, `cleanImage`, `poweroff`. Unknown message types and unknown fields are refused; strings and lists have length limits; Spec is silent on the limits), `EventMessage.swift` (the events channel's envelope, port 1022 where spec 14.3 says 1026: sequence number, step output with stream and bytes; the host's acknowledgement), the protocol number (current 1; the host accepts current and previous, B13). Run-VM messages of 14.3 are M2 and are refused as unknown. Fixtures `tests/fixtures/vsock/*.json` and `*.hex`, one per message and per refusal case.
- Acceptance: `swift test --filter AviaryKitTests.GuestFrameTests` (round trip; a 1 MiB payload accepted, 1 MiB plus one refused; byte-by-byte delivery; unknown type and unknown field refused; every fixture decodes to its expected value and encodes to the same bytes); `AVIARY_PROPERTY_ITERATIONS=20000 swift test --filter AviaryKitTests.GuestFrameFuzzTests` (seeded mutations: no crash, a value or an `AviaryError`).
- Spec tests now: S-2 (L7413-7416) vsock half at unit level: oversized and malformed frames, invalid control messages. Later: S-2 with a hostile root guest, M7; GU-7 needs root, deferred.

### Task 3. Image key, step format and manifest

- Network: offline. Builder: strong. Follows Q12: the guest version is the app version plus the first 12 hex digits of the guest binary's SHA-256, and the key uses the full digest. The host computes the digest from the bundled binary, since a binary cannot carry its own digest.
- Goal: the image key of 8.4 step 1 and the manifest of 8.6.
- Read: spec 8.4 step 1 (L3291-3295), 8.5 (L3353-3406), 8.6 manifest (L3409-3437), 13.4 image rows (L5370-5435), 13.10 `images` (L5795-5801); ADR 0006 Images row; M0 plan Q8 (RFC 8785); M0 `ConfigTypes.swift` key table (`keyClass`), `EffectiveConfig.swift`; R8.
- Creates in `daemon/aviaryd/Images/`: `ImageKey.swift` (SHA-256 over the canonical JSON of: the effective image-class values, `image.rosetta` among them, the base image digest, the guest binary's full SHA-256, the build-step format version), `StepFormat.swift` (the format version, starting at 1, and how `image.packages.apt` and `image.steps` become `provisionStep` scripts; Spec is silent on the apt flags), `Manifest.swift` (every field of 8.6, written as canonical `manifest.json`).
- Acceptance: `swift test --filter AviaryImagesTests.ImageKeyTests` (for every image-class key that v1 accepts, a change changes the key; for every run-class key a change leaves it; base digest, guest binary digest and step format each change it; the same inputs give the same key; YAML key order and comments do not matter; an explicit default equals an absent key); `swift test --filter AviaryImagesTests.ManifestTests`.
- Spec tests now: GI-5 and GI-6 (L7216-7220), key half. Later: GI-5 "starts a build" and GI-6 "the next run uses the new value" in M2 (runs); status half in task 31.

### Task 4. Storage: image, build and VM records, data folder

- Network: offline. Builder: standard. Follows Q13 (id formats).
- Goal: everything M1 stores, on the M0 database.
- Read: spec 13.9 (L5743-5766), 13.10 `images`, `image_builds`, `vms` (L5795-5812) and indexes (L5886-5888), 13.11 (L5891-5895), 13.12 (L5920-5947); handover section 14 on `logBlob` and `blob_refs`; M0 `Storage/` and `Models/`.
- Creates or edits: `Storage/Records.swift` (record conformances for ImageBuild and VM), `Storage/ImageQueries.swift` (current version per project, agent and guest; versions; builds by state; start-up query that finds running builds; activation in one transaction that sets `current` and supersedes the previous version), `Storage/VMQueries.swift`, `Storage/VMIDAllocator.swift`, `Storage/DataFolder.swift` (subfolders `downloads/`, `images/base/`, `images/project/`, `images/.building/`, `vms/`; Time Machine exclusion of `vms/`, `images/`, `downloads/` through an injected call whose real form runs `tmutil addexclusion`, never called by tests), `shared/AviaryKit/Sources/AviaryKit/Models/IDs.swift` (VM ids `vm-` plus a decimal counter of at least three digits from the database, never reused; build ids `build_` plus a ULID (Q13); removing the `TODO(M1)`).
- Acceptance: `swift test --filter AviaryStorageTests.ImageRecordTests`, `...VMRecordTests`, `...DataFolderTests` (activation interrupted mid-transaction leaves the old version current; ids allocate in order and never repeat; a database made by M0 opens unchanged).
- Spec tests: groundwork for GI-9, GI-12, GI-13.

### Task 5. Image status and retention

- Network: offline. Builder: strong. Follows Q14. Q11 and Q14 add no gate row: `image.rosetta` and `images.autoRebuild` stay accepted as M0 built them.
- Goal: the status table and retention of 8.6 as pure functions.
- Read: spec 8.5 (L3353-3361), 8.6 status and retention (L3440-3478), 13.12 image rows (L5925-5947), 5.16 images rows (L1998-2009), OD-1 (L7803-7807), TODO-4 (L7619-7633); ADR 0006 Images row; the Q14 ruling in section 1.
- Creates: `daemon/aviaryd/Images/ImageStatus.swift` (from versions, builds, the current key, the age limit and the set of versions in use: exactly one of Ready, Building, Build failed, Outdated, Missing, with the In use count and what a run does per the Runs column), `Retention.swift` (keep the current version, the previous `images.keepVersions` minus 1 Ready versions and every version in use; a failed build never deletes a version; base images kept until no current Golden Image or running VM uses them; logs of failed builds 30 days). In `ImageStatus.swift`, the v1 reading of `images.autoRebuild` (Q14) as a pure function for M2: with the key true, an image whose key no longer matches or that is past `images.maxAgeDays` is rebuilt at its next use; with the key false it is only marked Outdated. `VersionGate.swift` and `V1Defaults.swift` stay unchanged.
- Acceptance: `swift test --filter AviaryImagesTests.ImageStatusTests` (every row of the 8.6 table; the GI-12 sequence Missing, Building, Ready, Building, Build failed, Outdated; both values of `images.autoRebuild` with a changed key and with an image past `maxAgeDays`); `...RetentionTests` (keepVersions 2 after five builds with one old version in use); `git diff --quiet -- daemon/aviaryd/Config/Meaning/VersionGate.swift daemon/aviaryd/Config/Defaults/V1Defaults.swift`.
- Spec tests now: GI-12 and GI-13 (L7253-7260) at logic level. Later: GI-12 by command in task 31, by screen in M6; the pinned-version half of GI-13 is not in v1.

### Task 6. Linux VM configuration and its inspection

- Network: offline. Builder: strong. Follows Q11: Rosetta stays in v1.
- Goal: the configuration of 8.2 for run and build VMs, the Rosetta share included, and the checks on the built object.
- Read: spec 8.2 (L3178-3236; Rosetta row L3230-3231), 8.5 Rosetta in the rebuild table (L3364-3370), 13.4 `image.rosetta` (L5389), 8.8 step 3 (L3530-3532), 8.11 (L3639-3655), MC-2 (L2578-2582), MC-5 (L2593-2595), NP-12 (L7114-7116), GI-3 (L7207-7210), GI-11 (L7237-7240); amendments B7, B14, B15; spike 1 finding; `spikes/s1-netdoor/launcher/main.swift` for the API only (spike code is never copied).
- Creates in `daemon/aviaryd/VM/`: `LinuxConfig.swift` (generic platform with a new machine identifier; EFI boot loader with a new variable store per VM; CPU and memory clamped to the framework's limits; balloon; root disk as a virtio block device over a disk image attachment with caching cached and synchronization fsync (B14); a read-only seed disk for base builds only (B13); entropy; a virtio console port on a file handle; a virtio socket device; one virtio network device on a file-handle attachment with a random locally administered MAC address; nothing else; a share is refused for build VMs and not offered in M1; when the image has `image.rosetta: true`, the Rosetta share of 8.2: a virtio file system device with tag `rosetta` over the framework's Rosetta directory share, for run VMs only (section 9 gives the reading for build VMs); when the framework reports Rosetta as not installed, the start is refused with a message that says so; M1 never installs Rosetta), `NetworkSocketPair.swift` (`socketpair(AF_UNIX, SOCK_DGRAM)` with the buffers of section 3, both ends close-on-exec), `ConfigInspection.swift` (on the built object: MC-2, MC-5, at most one file system device in M1 and only the Rosetta share with tag `rosetta` when the image asks for it, no graphics, keyboard, pointer, audio or USB, the seed read-only, the B14 modes; any violation refuses the start).
- Acceptance: `swift test --filter AviaryVMTests.LinuxConfigTests` (each 8.2 row checked on the object; two configurations have different machine identifiers and MAC addresses; the locally administered bit is set; a build configuration with a share is refused; a run configuration of an image with `image.rosetta: true` has exactly one file system device, tag `rosetta`, over the Rosetta share, and one without it has none; a build configuration never has one; "not installed" refuses the start; inspection flags a hand-made object with a NAT attachment, one with a shared directory, and one with a file system device of another tag or another share type). If `validate()` needs the entitlement in an unsigned test process, the builder moves those cases into the runner of task 20 and says so; this was not checked.
- Spec tests now: MC-2 (with its Rosetta clause, L2581-2582) and MC-5 on the object; NP-12 shape at unit level; GI-3 configuration half. Spec 17 has no test id for Rosetta. Later: GI-3 disk half, GI-11 and the Rosetta boot in task 31; NP-12 in full with `av-netstack` in M3.

### Task 7. Disk operations and free space

- Network: offline. Builder: standard.
- Read: spec 8.2 root disk row (L3193-3196), 8.3 step 2 (L3247-3248), 8.4 steps 3 and 9 (L3299-3300, L3332-3334), 8.8 step 3 (L3530-3532), 13.9 (L5751-5757), 13.12 VM disks (L5920-5923), GI-7 (L7222-7223); amendment B13 (image clones); ADR 0007 (thresholds); spec 8.3 target of 8 GB (L3274).
- Creates in `daemon/aviaryd/VM/`: `DiskOps.swift` (clone with `clonefile(2)` and `CLONE_NOFOLLOW`; after a clone clear `uchg` and set mode 0600 (B13); grow a RAW file sparsely, never shrink; seal: streaming SHA-256 of the RAW, files 0444, folder 0555, `chflags uchg`; unseal before delete; delete a VM folder), `FreeSpace.swift` (free space of the data folder's volume; the ADR 0007 thresholds as constants: no build below 8 GB plus 5 GB, no run below 5 GB, pause below 2 GB; each refusal says what can be deleted).
- Acceptance: `swift test --filter AviaryVMTests.DiskOpsTests` (a clone of a sealed file is writable and 0600 while the source is unchanged; a write to a sealed file fails; the digest equals `shasum -a 256`; a 100 GiB sparse file grows with no change in `du`); `...FreeSpaceTests` (injected values at each threshold); `AVIARY_MEASURE=1 swift test --filter AviaryVMTests.DigestTimingTests` prints the seconds to hash a 100 GiB sparse file (no disk used; answers the risk in section 9).
- Spec tests now: GI-7 at file level. Later: GI-7 after 10 boots, task 31.

### Task 8. Helper supervisor

- Network: offline. Builder: strong.
- Read: spec 6.4 (L2536-2548), 14.4 (L6220-6272), 15.5 sandbox launch (L6547-6549), 6.1 `avx-imagebuilder` row (L2451-2453); amendments B6, B16; spike 1 surprises 3 and 4.
- Creates: `daemon/aviaryd/Gateway/HelperSupervisor.swift` (an actor: `posix_spawn` with only the listed descriptors inherited at fixed numbers and every other descriptor closed; an optional `/usr/bin/sandbox-exec -f <profile>` prefix; the parent closes its copy of each handed-over descriptor; a process source reports exit status and signal; stderr JSON lines go to a log sink; stop with SIGTERM, then SIGKILL after a grace period).
- Acceptance: `swift test --filter AviaryGatewayTests.HelperSupervisorTests` (the child sees exactly the passed descriptors; a killed child is reported within 1 s; after it dies the other end of its socket pair reads end of file, which shows the parent closed its copy; stderr lines reach the sink).
- Spec tests: groundwork for NP-13 (L7118-7121) and the gateway crash of ADR 0007, both M3.

### Task 9. Image builder: download and checksum

- Network: offline. Builder: strong. Follows Q4: the image comes from a dated release folder pinned in the app and changed only by a commit, never from a folder that moves.
- Read: spec 8.3 step 1 (L3243-3245), 8.1 OS image row (L3128-3134), 6.1 `avx-imagebuilder` row (L2451-2453), 6.2 B4 (L2490-2492), 13.9 downloads (L5750), 15.2 (L6353-6411); amendment A7 (address list); spike 1 finding "Checksum verification" and `spikes/s1-netdoor/fetch-image.sh`.
- Creates in `imagebuilder/`: `cmd/avx-imagebuilder/main.go` (subcommands `fetch`, `convert`, `seed`; JSON lines on stderr), `internal/fetch` (HTTPS only, standard library; resume with Range; temporary file, then rename; redirects only to HTTPS), `internal/netcheck` (a dial guard that refuses the always-blocked list of A7, private ranges and the Mac's own addresses), `internal/sums` (parse `SHA256SUMS`, find the image's line, stream SHA-256), `internal/fetch/source.go` (the pinned release folder as one constant; tests use a fixture value; the real folder name is read from Ubuntu's server and written in the commit that prepares B1, not from memory). Signature checking is task 25; until it exists, `fetch` never marks a download verified.
- Acceptance: `cd imagebuilder && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./...` (against a local test TLS server with an injected dialer: resume after a cut; a wrong checksum refused and the file removed; a redirect to HTTP refused; the guard refuses 127.0.0.1, 169.254.0.1, 10.0.0.1 and `::ffff:127.0.0.1`; `fetch` without a verifier exits non-zero); `GOTOOLCHAIN=local /opt/homebrew/bin/go test -fuzz=FuzzSums -fuzztime=60s ./internal/sums`.
- Spec tests: the "checksum check" part of 16.2 at unit level.

### Task 10. Base seed template and agent definition

- Network: offline. Builder: strong. Follows Q5 (amendment B20) and Q6.
- Read: spec 8.3 (L3239-3276), 8.4 step 7 (L3326-3330), 12.1 (L4935-5019), 12.3 (L5030-5053), 11.8 (L4887-4911), 7.5 managed settings (L2816-2817), 14.5 (L6275-6305); amendments B13, B15, B20; spike 1 surprises 1, 2 and 6; spike 2 brief step 2 (the image's default user already holds uid 1000).
- Creates: `imagebuilder/templates/base-user-data.tmpl` (cloud-config: mask `serial-getty@hvc0.service` in `bootcmd`; no default user; user `agent` with uid 1000, shell bash, no sudo; the packages of 8.3 step 5 without `mise` (Q6); Node.js 22 LTS as the official linux-arm64 tarball from Node.js downloads, checked against a SHA-256 in the template; Claude Code by its native installer at the pinned version, the downloaded binary checked against a SHA-256 in the template, and no `npm install` (B20); `console=hvc0` on the kernel command line and `update-grub`; `aviary-guest` copied from the seed device to `/usr/local/libexec/aviary-guest` with `aviary-guest.service` enabled; minimal managed settings, with only `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` in `env` until spike 3 has run (Q6), root-owned 0644; remove `openssh-server`, `snapd`, `unattended-upgrades`; disable `apport`; disable cloud-init for later boots; start `aviary-guest` last, per R6), `imagebuilder/templates/meta-data.tmpl`, `imagebuilder/internal/seed/render.go` (Go `text/template` with missing keys as errors), `apps/Aviary/Resources/agents/claude-code.json` (the 12.1 definition whose `install.script` runs the native installer instead of `npm install -g`, B20). The installer's address, how it takes a version, its checksum source, the download host and the version are template values in this task: they are read from Claude Code's official documentation before B2 and written by the managing session in one commit with the two SHA-256 values, never from memory; `daemon/aviaryd/Images/AgentDefinition.swift` (decodes the `install` block; refuses unknown top-level keys; the full schema is M8).
- Acceptance: `cd imagebuilder && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./internal/seed/...` (golden output for fixture values; every item of the list above is present; an unset value fails; the output contains no `npm install` and no `mise`; a binary whose SHA-256 differs from the template's makes the install script exit non-zero); `swift test --filter AviaryImagesTests.AgentDefinitionTests`.
- Spec tests: none now. GU-1 image half and GU-10 file half in task 30.

### Task 11. Guest: manifest, clean, disk grow, health, Rosetta, unit

- Network: offline. Builder: standard.
- Read: spec 8.2 Rosetta row (L3230-3231), 8.4 step 7 (L3326-3330), 8.6 manifest (L3414-3437), 6.1 guest row (L2466-2470), 14.5 (L6302-6305); amendments B13 (the guest grows the partition and file system), B14, B15.
- Creates in `guest/linux/`: `internal/manifest` (installed packages from `dpkg-query`, setuid and setgid files on the root file system without crossing mounts), `internal/clean` (the list of 8.4 step 7: build CA, shell histories, `/tmp`, `/var/tmp`, package caches, logs; empty `/etc/machine-id`; delete `/var/lib/aviary/`; fail when any path under the project path exists), `internal/disk` (grow the root partition and file system when the disk is larger; commands through an injected runner), `internal/health` (tag `aviary_health`: checksums of system libraries every few seconds and a watch on kernel messages; any mismatch is reported to the console and the event channel), `internal/rosetta` (when the VM has a file system device with tag `rosetta`, mount it read-only and register its runtime for x86-64 Linux binaries with the kernel; without the device, do nothing; Spec is silent on the mount point and on who registers it; commands through an injected runner), `packaging/aviary-guest.service`. Every file operation works on an injected root so tests run on the Mac in a temporary folder.
- Acceptance: `cd guest/linux && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./internal/... && GOTOOLCHAIN=local /opt/homebrew/bin/go test -tags aviary_health ./internal/health/... && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 GOTOOLCHAIN=local /opt/homebrew/bin/go build -trimpath ./...`.
- Spec tests: groundwork for GI-3 (no project path on the disk). The Rosetta boot is in task 31.

### Task 12. vsock frames and control messages, Go

- Network: offline. Builder: standard.
- Read: as task 2; task 2's Swift files and fixtures.
- Creates: `guest/linux/internal/proto` (the same frame limits; message structs decoded with unknown fields refused; an outbox that keeps up to 8 MiB of unacknowledged events and sends them again after a reconnect, spec 14.3 L6213-6217; the guest takes one host connection per channel at a time, so a reconnect comes after the old connection closed (Q3)), fuzz tests.
- Acceptance: `cd guest/linux && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./internal/proto/...` (every fixture decodes and encodes to the same bytes); `GOTOOLCHAIN=local /opt/homebrew/bin/go test -fuzz=FuzzFrame -fuzztime=60s ./internal/proto` and the same for `FuzzControl`.
- Spec tests: none named; guest half of the 7.7 frame rules.

### Task 13. Host guest channels (A1 direction)

- Network: offline. Builder: strong. Follows Q3 and Q9.
- Read: spec 14.3 (L6160-6217), 7.7 (L2893-2896), 8.8 step 7 (L3539), 11.4 (L4803-4806), 16.2 hello within 10 s (L6664); amendments A1, B13, B18; ADR 0007 (heartbeat clock).
- Creates in `daemon/aviaryd/Telemetry/`: `GuestChannels.swift` (connects to each guest port through an injected connector, whose real form wraps the virtio socket device's connect; retries until the guest listens; one connection per channel; the `hello` check of the protocol number; with no `hello` after 60 s (spec 8.8 step 7, L3539) the VM is reported as "no response from the VM" and nothing is stopped, for run and build VMs alike (B18, Q9)), `EventIngest.swift` (the events channel, port 1022: sequence check, acknowledgement every 64 messages or 100 ms, a gap hook, step output to the build log), `RateLimit.swift` (per-VM limits of 7.7; numbers marked "Spec is silent"), `Heartbeat.swift` (a control message on port 1020 every 2 s, Q3; age on a clock that does not advance during sleep).
- Acceptance: `swift test --filter AviaryTelemetryTests` (a fake guest over socket pairs: `hello` accepted; the previous protocol accepted, an older one refused with the rebuild message; an oversize frame and an unknown type close the channel and are recorded; 70 events acknowledged as specified; a resend after reconnect is deduplicated; a flood is limited; no `hello` sets "no response from the VM" and the VM is not stopped).
- Spec tests now: S-2 host vsock half at unit level. Later: hello within 10 s in task 31; GAP events need M5.

### Task 14. CLI `aviary image status, list, logs`

- Network: offline. Builder: standard. Follows Q2: these three commands read the database read-only; M2 moves them behind XPC.
- Read: spec 14.2 image rows (L6119-6128) and exit codes (L6152-6154), 8.6 statuses (L3440-3474), 14.1 image group (L6041-6046).
- Creates: `cli/aviary/ImageCommand.swift` (`status [--agent <id>]`, `list`, `logs [<build-id>] [-f]`, reading the database read-only and the live build log; `--agent` other than `claude-code` refused with the version-gate message), one registration line in `AviaryCLI.swift`.
- Acceptance: `swift test --filter AviaryCLITests.ImageCommandTests` (fixture database in a temporary data root: each status printed with version, digest and In use count; follow mode ends when the build ends).
- Spec tests now: GI-12 command surface against fixtures.

### Task 15. Guest core: session, provisioning, events

- Network: offline. Builder: strong.
- Read: spec 14.3, 14.5 (L6275-6305), 8.4 steps 5 to 7 (L3315-3330), 6.1 guest row (L2466-2470), 11.4 (L4803-4806); amendments A1, B18.
- Creates in `guest/linux/`: `cmd/aviary-guest/main.go` (wiring; the listener is injected, the real one is task 26), `internal/provision` (each `provisionStep` runs `/bin/bash -euo pipefail` as root in `/root` with the build's environment; the timeout kills the step's process group; output streams as events; returns `stepResult`), `internal/agent` (one host connection per channel at a time; a peer that is not the host is refused; `hello` on connect with the image id from `/etc/aviary/image.json`; heartbeat every 2 s; handles the build messages of task 2; refuses run-VM messages in M1).
- Acceptance: `cd guest/linux && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./...` (a scripted host drives `configureBuild`, two steps of which one exits 1, `collectManifest`, `cleanImage`, `poweroff`; a step timeout kills a `sleep` child tree; output order holds; a second connection on the control channel is refused; a peer other than the host is refused); the Linux cross build of task 11.
- Spec tests: groundwork for GI-9 and GI-1.

### Task 16. VMManager

- Network: offline. Builder: strong. Follows Q9.
- Read: spec 8.8 steps 2, 3, 6, 7 and 10 (L3526-3557), 8.7 (L3481-3514), 8.11 (L3639-3655), 6.4 (L2542-2545), 13.9 `vms/` (L5756-5757), 13.10 `vms` (L5809-5812), 13.12 VM disks (L5920-5923), 5.16 `advanced.keepVM` (L2086); amendments B7, B14, B15, B18; ADR 0007; handover section 7 (the VM core must not assume a coding agent in a terminal).
- Creates in `daemon/aviaryd/VM/`: `VMManager.swift` (an actor: allocate the id, clone the disk into `vms/<vm-id>/` (build VMs: into `images/.building/<build-id>/`, spec 8.4 step 3), build and inspect the configuration (task 6), start, console lines with timestamps to `console.log` and a sink, open the guest channels (task 13), stop by asking for `poweroff`, waiting 10 s and calling `stop()`, then delete the folder or set `deleteAfter` 24 h later with `advanced.keepVM`; every state change goes to the `vms` table; at start-up, VMs left by a dead daemon are marked stopped and their folders deleted), `VMDriver.swift` (a protocol over the framework's VM object, so tests use a fake; the real driver runs on its own queue), `MemoryBudget.swift` (75% of physical memory by default; waiting requests first in, first out), `DiskWatch.swift` (below 2 GB free, running VMs are paused and the pause recorded; Spec is silent on resuming). No call to save machine state exists.
- Acceptance: `swift test --filter AviaryVMTests.VMManagerTests` (with the fake driver and a fake clock: records in order; stop forces after 10 s; the folder is gone after stop; `keepVM` sets `deleteAfter`; a second VM waits for budget; 1.9 GB free pauses; restart recovery); `! grep -rn saveMachineState daemon/aviaryd`.
- Spec tests now: the 16.2 "stopping deletes the clone" logic. Later: real boots in task 31.

### Task 17. Golden Image build driver and queue

- Network: offline. Builder: strong. Follows Q8, Q9 and Q15.
- Read: spec 8.4 (L3279-3342), 8.5, 8.6, 6.3 flow 2 (L2503-2505), 6.4 (L2542-2545), 7.8 build VMs (L2960-2961), 13.10 `image_builds` (L5803-5807), 13.11, TODO-2 (L7586-7609), TODO-4 (L7619-7633), 17.6 GI-3, GI-4, GI-9, GI-14 (L7207-7263); amendment B7 (builds use Small); ADR 0006 Images row; ADR 0007; R9.
- Creates in `daemon/aviaryd/Images/`: `BuildQueue.swift` (an actor; one build at a time; first in, first out; budget with the Small profile), `BuildDriver.swift` (8.4 steps 1 to 10 for v1: a Ready version with the same key becomes current and nothing is built; free-space check; clone the base disk; grow to `image.disk`; boot a build VM with no share and no seed; `configureBuild` with no CA and no credential; no boot or heartbeat timeout fails the build on its own (Q9); one `provisionStep` for `image.packages.apt`, then each of `image.steps`, each with its timeout (default 30 minutes); `image.verify`, then the guest answers and the agent's verify command passes; `cleanImage` with the project path (Q17; Spec is silent); `poweroff`; seal; move to `images/project/<image-id>/`; activate in one transaction; on failure stop at the failing step, keep the log, delete the folder (or keep it 24 h with `advanced.keepVM`), change nothing else, never retry), `ImageStore.swift` (the version a VM boots from, per the Runs column of 8.6; no image section means the base image is used), `BuildLog.swift` (R9; `blob_refs` as the handover records).
- Acceptance: `swift test --filter AviaryImagesTests.BuildDriverTests` (fake VM manager and fake guest: the success path fills every manifest field; the same key twice skips the second build; a step exiting 1 gives Build failed with `failedStep`, the previous version current, no folder left and a readable log; a cancel mid-step gives the same; a daemon death mid-build followed by a restart gives `failed` with the reason "interrupted: aviaryd stopped" (Q15) and no folder; free space below 13 GB refuses with the message; no image section uses the base and builds nothing; `configureBuild` holds no credential and the VM no share).
- Spec tests now: GI-4 key half, GI-9 logic, GI-14 logic, GI-3 configuration half. Later: real in task 31.

### Task 18. Base image build

- Network: offline. Builder: strong. Follows Q5 (B20) and Q16.
- Read: spec 8.1 (L3126-3171), 8.3 (L3239-3276), 12.1 install (L4954-4958, L4987-4989), 6.1 `avx-imagebuilder` row (L2451-2453), 13.9 downloads and `images/base/` (L5750-5752), 13.10 `images` (L5795-5801); amendments B7, B13, B14, B15, B20; ADR 0007; R6.
- Creates: `daemon/aviaryd/Images/BaseImages.swift` (8.3 steps 1 to 9 through `avx-imagebuilder` under the helper supervisor, with no sandbox prefix: Q16 allows this in Debug builds only, so a Release build refuses to start the image builder until `imagebuilder.sb` exists in M3, an open gap until then; fetch into `downloads/<os-image>/`, shared by every agent's base; convert; grow; render the seed with the agent definition and the guest binary from the bundle; boot a build VM with the seed disk read-only; wait for the guest's `hello` (B18); run the agent's verify command as a step; `collectManifest`; `cleanImage`; `poweroff`; seal into `images/base/<base-id>/`; record the version per base definition and agent; mark Ready; record duration and real disk use against the targets of L3274). Spec is silent on a base image's `imageKey`; the builder proposes one and marks it.
- Acceptance: `swift test --filter AviaryImagesTests.BaseImageTests` (fake image builder and fake VM manager: steps in order; a failed fetch or verify leaves no base and no folder; the seed is attached read-only and only to base builds; a second base version makes the Golden Images on the first Outdated; a Release build refuses to start the unsandboxed image builder).
- Spec tests: groundwork for the 16.2 base condition and the "base update" step of GI-12.

### Task 19. `aviaryd` foreground mode and `aviary image build`

- Network: offline. Builder: standard. Follows Q2.
- Read: spec 14.2 (L6119-6128, L6152-6154), 6.4 (L2537-2545), 13.9 logs (L5762); R4; the Q2 ruling.
- Creates: `daemon/aviaryd/Daemon/main.swift` and `Daemon/ForegroundCommands.swift` (`aviaryd image build --project <path>`, `aviaryd base build`; data and configuration roots overridable in Debug builds only; the lock of R4; start-up recovery), `cli/aviary/ImageBuildCommand.swift` (starts `aviaryd` from the bundle, `Contents/MacOS/aviaryd` beside `Contents/Helpers/aviary`, or from `AVIARY_DAEMON` in Debug builds; follows the log; exit 69 when the image cannot be built), one registration line in `AviaryCLI.swift`.
- Acceptance: `swift test --filter AviaryCLITests.ImageBuildCommandTests` (a stub daemon script: arguments, log follow, exit codes); `swift build --product aviaryd`; a second `aviaryd` on the same temporary root exits with "already running".
- Spec tests: none new.

### Task 20. Integration runner and scenarios

- Network: offline (writing it). Builder: standard.
- Read: spec 16.2 done-when (L6662-6666), 17.1 (L6852-6857), 17.6 (L7196-7263), 17.11 (L7485-7486, L7495-7496), 8.2 Rosetta row (L3230-3231); amendments A1, B14, B18; ADR 0007; spike 1 finding "What was run" and surprise 5; section 7 of this plan.
- Creates: `tests/integration/runner/` with one file per scenario: `smoke` (task 29), `build-base` (30), `boot-hello`, `stop-deletes`, `vsock-a1`, `two-boots`, `seal-digest`, `golden`, `failures`, `status-sequence`, `retention`, `rebuild-timing`, `rosetta` (31), `measure-boot` (32); a smoke seed `tests/fixtures/images/smoke-user-data` (installs `aviary-guest` from the seed, masks the getty, no network); fixture Project files under `tests/fixtures/images/`, among them the v1 form of GI-1 (Q8: `image.packages.apt`, one `image.steps` entry that installs a runtime by script, one that downloads a tool and checks its SHA-256, and `image.verify` for each) and one with `image.rosetta: true`; a small x86-64 Linux test program, built from Go source in the repository with `GOOS=linux GOARCH=amd64` (no download), for the `rosetta` scenario. Every scenario refuses without `AVIARY_ALLOW_VM=1`; uses the roots of R3; checks free disk against ADR 0007 and the 1-minute load average against the CPU count before every boot and records both; uses `aviary-guest-health` (R10) and fails on any health report, "Illegal instruction" or kernel Oops on the console; writes JSON lines with timings; deletes its VM clones and prints what it left on disk, with sizes.
- Acceptance: `make integration-build`; `! "$(swift build --show-bin-path)/aviary-integration" boot-hello` (the refusal); `swift test --filter AviaryIntegrationRunnerTests` (guards with fake free-space and load sources).
- Spec tests: none here; it carries the cases to tasks 29 to 32.

### Task 21. Release build network guard

- Network: offline. Builder: standard. Follows Q1: no NAT attachment in any build.
- Read: spec 16.2 (L6653-6656), NP-12 (L7114-7116), MC-5 (L2593-2595).
- Creates: `Makefile` target `check-release-network` and `tests/security/release-network.sh` (builds `aviaryd` in Release and in Debug and fails if either references `VZNATNetworkDeviceAttachment` or `VZBridgedNetworkDeviceAttachment`, since Q1 allows no NAT attachment anywhere; also fails if the Release `av-netstack` contains the development relay; a self-test with an injected reference must fail).
- Acceptance: `make check-release-network`; `tests/security/release-network.sh --self-test`.
- Spec tests now: the release half of NP-12; MC-5 for every build of `aviaryd`. Later: NP-12 in full, M3.

### Task 22. Independent review: vsock protocol, both sides

- Network: offline. Builder: strong, not the builder of tasks 2, 12, 13 or 15.
- Read: spec 14.3, 7.7, 6.2 B1; amendments A1, B13; the code of tasks 2, 12, 13, 15. Not this plan's rulings first: read the spec, then the code.
- Creates: review tests only, `shared/AviaryKit/Tests/AviaryKitTests/GuestProtocolReviewTests.swift` and `guest/linux/internal/proto/review_test.go`, each failing case marked with the finding; a reply listing every finding with its severity. Checks at least: the length field before any allocation, integer overflow on the length, the peer check of A1 (including a connection from inside the guest through the local CID), resend and sequence handling, rate limits.
- Acceptance: the reply; after the owning builders fix the findings, `make test` exits 0 with the review tests enabled.
- Spec tests: S-2 unit level, strengthened.

### Task 23. Independent review: build and VM failure paths

- Network: offline. Builder: strong, not the builder of tasks 16 to 18.
- Read: spec 8.4 failure paragraph (L3339-3342), 8.6 retention, 6.4, TODO-2, TODO-4; ADR 0007; amendments B13, B16, B18; the code of tasks 7, 8, 16, 17, 18.
- Creates: review tests in `daemon/aviaryd/Images/Tests/AviaryImagesTests/FailureReviewTests.swift`; a reply with findings. Checks at least: no partial image is ever listed; activation is one transaction; a sealed folder is never left half sealed; cleanup after a crash; no timeout ends a VM on its own; free-space refusals.
- Acceptance: as task 22.
- Spec tests: GI-9 logic, strengthened.

### Task 24. Fetch and pin Go modules and the Ubuntu key

- Network: download, approval point D1. Builder: standard.
- Read: spec 15.2 (L6353-6411); the rulings on Q1 and Q4; ADR 0008.
- Does: in `guest/linux`, `github.com/mdlayher/vsock` (with `golang.org/x/sys`, already cached); in `imagebuilder`, `github.com/lima-vm/go-qcow2reader`, `github.com/kdomanski/iso9660` and `github.com/ProtonMail/go-crypto` (ADR 0008); in `gateway`, `gvisor.dev/gvisor` on its `go` branch and `github.com/containers/gvisor-tap-vsock` (spike 1 used commit `9680d69bf798` and v0.9.0). `go mod tidy` in each module; record versions and licences for the managing session, `ProtonMail/go-crypto` first, since ADR 0008 leaves both to be confirmed at D1. The Ubuntu cloud image signing public key into `imagebuilder/keys/`. The task compares the fetched key's fingerprint with the one the owner confirmed before D1 (section 7) and stops without writing the key if they differ.
- Acceptance: `GOPROXY=off GOFLAGS=-mod=mod make build-go test-go` exits 0 after the fetch; `git diff --stat` shows only `go.mod`, `go.sum` and `imagebuilder/keys/`.
- Spec tests: none.

### Task 25. Image builder: signature, qcow2 to RAW, seed ISO

- Network: needs D1; no network during the task. Builder: strong.
- Read: spec 8.3 steps 1 to 3 (L3243-3250), 15.2 (L6406-6407); amendment B13; spike 1 finding (the spike used `qemu-img` and `hdiutil`).
- Creates in `imagebuilder/internal/`: `verify` (detached OpenPGP signature of `SHA256SUMS`, checked against the bundled key only; no key server at run time), `qcow` (qcow2 to RAW that leaves zero clusters as holes, then grows the file), `seed/iso.go` (ISO 9660 labelled `cidata` holding `user-data`, `meta-data` and the guest binary, with names cloud-init finds); `fetch` now marks a download verified only after signature and checksum pass.
- Acceptance: `cd imagebuilder && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./...` (a test key signs a test `SHA256SUMS`: a good signature passes, a changed byte fails, another key fails; the bundled key parses and has the fingerprint recorded in task 24; a small committed qcow2 fixture converts to a RAW whose SHA-256 is recorded, made once with the Mac's `qemu-img`, and the RAW is sparse; the ISO read back lists exactly the three names under the label `cidata`).
- Spec tests: 16.2 "download, signature and checksum check, qcow2 to RAW, cloud-init seed" at unit level; real use in task 29.

### Task 26. Guest vsock listener and A1 probe

- Network: needs D1. Builder: strong. Follows Q3.
- Read: spec 14.3 (L6160-6217), 14.5; amendment A1.
- Creates: `guest/linux/internal/vsock` (listens on ports 1020 to 1023 (A1, Q3), all below 1024; accepts only peer CID 2; one connection per port at a time), wiring in `cmd/aviary-guest`; `cmd/aviary-a1probe` (tag `aviary_test`; run as an unprivileged user, it tries to bind each channel port, to connect to the host on ports 1024 to 1027 (the spec's ports) and 1020 to 1023, and to connect to the guest's own ports through the local CID, and prints each result).
- Acceptance: `cd guest/linux && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./... && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 GOTOOLCHAIN=local /opt/homebrew/bin/go build -trimpath -tags aviary_test ./cmd/...`. vsock does not run on macOS; the real test is task 31.
- Spec tests: the A1 security test, in task 31.

### Task 27. Build network for development

- Network: needs D1. Builder: strong. Follows Q1: a first `av-netstack` with a Debug-only relay; no NAT attachment.
- Read: spec 16.2 (L6653-6656), 10.2 and 15.2 gVisor rows (L6382-6386), MC-5, MC-7 (L2612-2614); amendments A7, B4, B17; spike 1 finding "Against the specification".
- Creates: `gateway/cmd/av-netstack` first cut with the switch, frame handling and DHCP of gvisor-tap-vsock (B17), and under build tag `aviary_devrelay` only, a relay of TCP and DNS to the internet that refuses the A7 always-blocked list and the Mac's own addresses; the VM manager starts it through the helper supervisor for build VMs in Debug builds only. No NAT attachment exists in any build. Run VMs keep the drained socket pair of R7.
- Acceptance: `cd gateway && GOTOOLCHAIN=local /opt/homebrew/bin/go test ./... && GOTOOLCHAIN=local /opt/homebrew/bin/go test -tags aviary_devrelay ./...` (a scripted guest gets a lease; a connection to 127.0.0.1 or the Mac's address is refused); `make check-release-network`.
- Spec tests now: NP-12 release half; MC-5 for build VMs.

### Task 28. M1 gate and traceability

- Network: needs D1. Builder: standard.
- Read: spec 16.2 done-when (L6662-6666), 17.12 (L7532-7533); section 10 of this plan; `docs/traceability.md`.
- Creates: `Makefile` targets `m1-gate` (the M0 gate's steps, the new suites, `check-release-network`, the Linux guest cross builds, 30 s of fuzzing per Go parser) and `m1-integration` (the scenarios of task 31 in order, under `AVIARY_ALLOW_VM=1`); the M1 rows of `docs/traceability.md` (the one file under `docs/` a builder may touch here, as M0 task 31 did).
- Acceptance: `make m1-gate` exits 0 with the network off.
- Spec tests: the conditions of 16.2 that can pass offline.

### Task 29. Smoke boots

- Network: approval point B1. Run by: the managing session.
- Does: `aviary-integration smoke`: downloads the Ubuntu image through `avx-imagebuilder` (fetch, signature, checksum, convert), boots a clone of the stock image with the smoke seed and a network device with no peer (R7), up to three times. Checks: the host connects to the guest and gets `hello` (A1 direction); heartbeats arrive; console lines arrive on `hvc0` (user space only: the stock kernel logs elsewhere, B15); stop deletes the clone; the health loop stays clean.
- Acceptance: `AVIARY_ALLOW_VM=1 make test-integration SCENARIO=smoke` exits 0.
- Spec tests now: the 16.2 image builder items for real; `hello` in the A1 direction.

### Task 30. Base image build on the Mac

- Network: approval point B2. Run by: the managing session.
- Does: `aviary-integration build-base`, up to three attempts.
- Acceptance: `AVIARY_ALLOW_VM=1 make test-integration SCENARIO=build-base` exits 0, and the result file shows: duration at most 600 s (16.2, L6662; spec 8.3 assumes 100 Mbit/s, L3274); real disk use at most 8 GB (L3274); a manifest with the Claude Code version, packages and setuid files; the installed `claude` binary has the SHA-256 written in the template and `claude --version` prints the pinned version (B20); `node --version` reports a 22 release; `agent` with uid 1000 and no sudo; the managed settings file owned by root, mode 0644; `console=hvc0` on the kernel command line; the getty masked; `openssh-server` and `snapd` absent; no `mise`; cloud-init disabled.
- Spec tests now: the 16.2 base condition; GU-1 (L7149-7151) image half; GU-10 (L7181-7182) managed-settings half. Later: GU-1 run half in M2; the sensor half of GU-10 is deferred with the sensor.

### Task 31. VM and Golden Image suite on the Mac

- Network: approval point B3. Run by: the managing session.
- Does, in this order: `boot-hello` (three boots; time from `start()` to `hello`, against 10 s), `stop-deletes`, `vsock-a1`, `two-boots` (two cold boots: different machine identifier, `/etc/machine-id` and `boot_id`, same digest at start), `seal-digest` (10 boots, then the digest again; writes to the sealed files fail), `golden` (the v1 form of GI-1 from Q8; GI-4; GI-14; GI-5 and GI-6 status half; GI-3 disk scan from a boot of the sealed image), `failures` (GI-9: a step exiting 1, a build cancelled mid-step, `aviaryd` killed mid-build), `status-sequence` (GI-12 through `aviary image status`), `retention` (GI-13 v1 form), `rebuild-timing` (adding one apt package), `rosetta` (a Golden Image of the fixture with `image.rosetta: true`; a VM booted from it has the `rosetta` device and runs the x86-64 test program; a VM from an image without the key has no such device and the program does not run; the build VM had no file system device).
- Acceptance: `AVIARY_ALLOW_VM=1 make m1-integration` exits 0.
- Spec tests now: GI-1 (v1 form), GI-3, GI-4 (image half), GI-5 and GI-6 (image half), GI-7, GI-9, GI-11 (cold form), GI-12 (command half), GI-13 (v1 form), GI-14; 16.2 hello within 10 s and stop deletes the clone; the A1 test; MC-2 for build VMs; MC-5; 17.11 Golden Image rebuild after one apt package within 3 min (L7495-7496); the Rosetta share of 8.2 (spec 17 has no test id for it).

### Task 32. Boot timing under load (optional)

- Network: approval point B4. Run by: the managing session.
- Does: `aviary-integration measure-boot` with the Mac deliberately loaded by a CPU load generator that the scenario starts and stops: time to `hello` and heartbeat gaps at load averages of about one and two times the CPU count.
- Acceptance: `AVIARY_ALLOW_VM=1 make test-integration SCENARIO=measure-boot` exits 0 and writes the table of measured timeouts that B18 and Q9 leave open.
- Spec tests: none; amendment B18 "exact timeouts stay open until M1 measures them".

## 7. Approval points

The owner approves each point separately. Sizes are estimates unless a source is named; each task reports the real figure before it starts the transfer where it can (apt prints its size; the size of Claude Code's binary is read before B2, Q5). Free disk is checked before each point, and the 13 GB threshold of ADR 0007 is not lowered (Q7).

| Point | Tasks | Downloads: what, from where, about how much | VM boots | Disk | Before it starts |
|---|---|---|---|---|---|
| D1 | 24, unlocking 25 to 28 | Go modules from `proxy.golang.org`: `mdlayher/vsock`, `lima-vm/go-qcow2reader`, `kdomanski/iso9660`, `ProtonMail/go-crypto` (ADR 0008), `gvisor.dev/gvisor` and `containers/gvisor-tap-vsock` (Q1). The Ubuntu cloud image signing public key (a few KB) from `keyserver.ubuntu.com`. About 35 MB in all, most of it gVisor (spike 1 saw the module cache grow by about 30 MB) | none | about 40 MB | The owner reads the fingerprint of the Ubuntu cloud image signing key on Ubuntu's own page and confirms it in chat; the value written from memory in spike 1 is not used until then (Q4). Task 24 stops if the fetched key has another fingerprint |
| B1 | 29 | The Ubuntu 24.04 arm64 cloud image, `SHA256SUMS` and `SHA256SUMS.gpg` from `cloud-images.ubuntu.com` (588 MB on 14 November 2026, spike 1). There is no local copy any more (section intro) | up to 3 smoke boots; the guest has no network | about 3 GB: the download, its RAW form and one clone | Free disk at least 13 GB (so B2 can follow); load average below the CPU count |
| B2 | 30 | Inside the build VM, through the first `av-netstack` and its Debug-only relay (Q1): apt packages from Ubuntu's arm64 archive (`ports.ubuntu.com`), estimated 150 to 300 MB; Node.js 22 for linux-arm64 from `nodejs.org`, about 25 to 30 MB; Claude Code by its native installer from the download host that the official documentation names (B20). No npm registry download for the agent, and nothing else in M1 downloads from the npm registry. About 0.3 to 0.5 GB per attempt | up to 3 build boots | at least 13 GB free at the start (ADR 0007); the base is expected at 3 to 4 GB, target at most 8 GB | Free disk checked (Q7). Read from Claude Code's official documentation, not from memory: the installer's address, how it takes a version, its checksum source and the download host; the size of the binary. The Claude Code version is pinned that day. The managing session writes these values, the binary's SHA-256 and Node.js 22's SHA-256 into the template and the agent definition in one commit, and states them to the owner with the request |
| B3 | 31 | One small apt package for the fixture project (under 1 MB per build that installs it). Rosetta needs no download: it is already installed on the development Mac (checked 20 November 2026). Optional: a second base build for the "base update" step of GI-12, 0.3 to 0.5 GB | about 38 boots (3 + 1 + 1 + 2 + 10 + 2 for Rosetta, about 14 builds, 2 verification boots); optional 1 base build | at least 13 GB free before each build and 5 GB before each boot, checked by the runner | B2 done; about two hours on a quiet Mac |
| B4 (optional) | 32 | none | 3 to 6 boots with the Mac loaded on purpose | small | The owner wants loaded figures; no other heavy work on the Mac |

## 8. Questions and their answers

All 17 questions were answered on 20 November 2026. Section 1 holds the full rulings; this is the short record.

| # | Question | Answer | Decided by |
|---|---|---|---|
| Q1 | How does a build VM reach the internet before M3? | A first `av-netstack` on the socket pair with a relay that exists only in Debug builds and refuses the Mac's own addresses; no NAT attachment anywhere. Until M3 a build step reaches the internet freely, so M1 runs only our own fixtures. | Owner |
| Q2 | Where do VMs run without XPC? | A foreground build mode in `aviaryd`, started by `aviary image build`; `status`, `list` and `logs` read the database read-only. M2 moves the calls behind XPC. | Managing session |
| Q3 | The vsock ports of A1 | Control 1020, terminal 1021, events 1022, bulk 1023; one host connection per channel at a time; heartbeat is a control message. Recorded in A1. | Managing session |
| Q4 | Image source and signature check | `ProtonMail/go-crypto` (ADR 0008); a dated release folder pinned in the app; the key carried in the app; the owner confirms its fingerprint before D1. | Owner |
| Q5 | Claude Code and Node.js in the base image | Claude Code by its native installer, not npm (amendment B20); version pinned on the day B2 is approved; the binary's SHA-256 in the template; installer address, checksum source and download host read from the official documentation before B2. Node.js 22 stays. | Owner |
| Q6 | What else the base image holds | No `mise`. Managed settings stay minimal until spike 3 has run. | Managing session |
| Q7 | Free disk | Checked before each approval point; the 13 GB threshold is not lowered. | Managing session |
| Q8 | The v1 form of GI-1 and the 16.2 done-when | `image.packages.apt`, a step that installs a runtime, a step that downloads and checks a tool, `image.verify` for each; recorded as "v1 form". | Managing session |
| Q9 | Timeouts for builds | As B18 for runs: no boot or heartbeat timeout fails a build on its own; the step timeout still does. | Managing session |
| Q10 | Metrics | C2 wins over spec 16.2: guest metrics are not in M1. The heartbeat stays. | Managing session |
| Q11 | Rosetta | Stays in v1, with no gate row. Task 6 builds the share, task 11 the guest side, task 31 tests it. Rosetta is already installed on the development Mac. | Owner |
| Q12 | The guest version in the image key | The app version plus the first 12 hex digits of the guest binary's SHA-256; the key uses the full digest. | Managing session |
| Q13 | VM and build id formats | `vm-` plus a counter of at least three digits, never reused; `build_` plus a ULID. | Managing session |
| Q14 | `images.autoRebuild` and `images.maxAgeDays` | `autoRebuild` stays on by default and ungated. True: an outdated or too old image is rebuilt at its next use (M2). False: it is only marked Outdated. | Owner |
| Q15 | A build cut by a daemon death | Stored as `failed` with the reason "interrupted: aviaryd stopped"; `interrupted` stays unused until M2. | Managing session |
| Q16 | The image builder's sandbox | None in M1, Debug builds only; `imagebuilder.sb` comes in M3. An open gap until then. | Owner |
| Q17 | Smaller points where the spec is silent | Accepted. The project path goes in `cleanImage`; the build allocates the image id at its start and writes `/etc/aviary/image.json` before `cleanImage`. The rate-limit numbers, resuming after a pause below 2 GB and a base image's `imageKey` are settled by the builder. Each is marked "Spec is silent:" in the code. | Managing session |

TODO and OD items M1 touches, none filled in: TODO-2 (L7586-7609; M1 implements only the "guaranteed now" column for builds); TODO-4 (no retry; cleanup after a crash goes no further than deleting the folder); TODO-5 (only ADR 0007's minimum); TODO-14 (build VMs get no credentials); TODO-15 (deferred with warm VMs); TODO-18 (no quotas); OD-1 (its default); OD-5 (never).

## 9. Contradictions and risks

Contradictions between the spec, the amendments and M0, with how this plan reads them:

- Spec 8.2 root disk (L3193-3196) against B14: B14 wins.
- Spec 8.2 control row (L3211-3212) and 14.3 (L6161-6162), the host listens on 1024 to 1027, against A1: A1 wins, with ports 1020 to 1023 (Q3).
- Spec 8.4 step 2 (L3296-3298), builds count like the project's run profile, against B7, builds use Small: B7 wins.
- Spec 8.8 step 7 (L3539) against B18: B18 wins, for builds as well (Q9).
- Spec 16.2 NAT (L6653-6656) against MC-5 (L2593-2595): MC-5 wins (Q1). No build of Aviary contains a NAT attachment; build VMs use the first `av-netstack`.
- Spec 16.2 "8.1 to 8.8 and 8.12" against C2 "8.1 to 8.8": C2 wins; no guest metrics in M1 (Q10).
- Spec 8.3 step 5 `mise` and 16.2 "a runtime and a tool" against ADR 0006: ADR 0006 wins; no `mise` (Q6) and the v1 form of GI-1 (Q8).
- Spec 6.1 `imagebuilder.sb` against C2's M3 sandbox work: C2 wins; the image builder runs without a sandbox in Debug builds only, an open gap until M3 (Q16).
- Spec 6.4 builds "failed" against M0's `interrupted`: the spec wins; `interrupted` stays unused until M2 (Q15).
- Spec 15.5, the command has no entitlement, against `aviary image build` in M1 without XPC: the command starts a foreground `aviaryd`, which holds the entitlement (Q2).
- Spec 12.1 and 12.3, Claude Code installed with `npm install -g`, and 8.3 step 4, build rules that allow the npm registry: amendment B20 wins; the native installer is used and the npm registry is not needed for the agent (Q5).
- Spec 8.2 share row (L3198-3202) and MC-2 (L2578-2582): build VMs have no file system device; the Rosetta share of 8.2 (L3230-3231) is one, and `image.rosetta` is an image key (8.5, L3364-3370). The spec does not say whether a build VM gets the Rosetta device. This plan reads MC-2 strictly: in M1 only VMs booted from a finished image get it, so an `image.steps` entry that needs x86-64 binaries fails in the build. The managing session can change this reading; tasks 6 and 31 then change.
- Spec 8.3 step 6 user `agent` with uid 1000 while the stock image's default user holds uid 1000 (spike 2 brief): the seed creates no default user (task 10).
- The handover lists a spike 1 cache that no longer exists: spike 2 and M1 both need the image downloaded again.

Risks:

| Risk | Effect | Where it is caught |
|---|---|---|
| `go-qcow2reader` or `iso9660` behave unlike `qemu-img` and `hdiutil` (never tried) | Bad base disk or a seed cloud-init does not read | Task 25 unit tests; task 29 |
| Hashing a 100 GB sparse RAW takes long (every byte is read, holes included) | Seal and GI-7 are slow | Task 7 measures; if too slow, a question on `image.disk`'s default |
| Deleted guest files keep their blocks on the Mac's disk (no discard through the virtio block device is assumed) | Images grow past the 8 GB target | Task 30 measures real use |
| "Hello within 10 s" fails on this Mac (spike 1: 7.5 to 9.1 s for a second boot of the stock image) | 16.2 done-when misses | Task 31 measures; cloud-init disabled in the base helps |
| `validate()` needs the entitlement in unit tests | Task 6's tests move into the entitled runner | Task 6 |
| Spike 2 shows the `agent` uid or share ownership must change | One base rebuild (a B2-like approval) | Spike 2, before M2 |
| Spike 3 changes the pin, managed settings or Node requirement | One base rebuild | Spike 3, before M2 |
| Claude Code's native installer behaves differently in cloud-init than on a desktop: where it puts the binary and for which user, and whether the binary updates itself in the VM. None of this is known from the repository | The pinned version or its SHA-256 no longer holds in a run VM, or `agent` cannot find `claude` | Read from the official documentation before B2 (Q5); task 30 checks the binary's SHA-256 and `claude --version` as `agent` |
| A loaded Mac stalls the guest (spike 1, surprise 5) | False failures in B3 | The runner refuses to boot above the CPU count (task 20) |
| Corruption under the B14 settings | A run of B3 fails with a health report | The health loop (R10); a repeat reopens B14 |

## 10. Closing conditions and spec tests

What can pass in M1, and where the rest first runs.

| Item | M1 status | Where it completes |
|---|---|---|
| 16.2 base image within 10 min | task 30 | |
| 16.2 Golden Image with packages, a runtime and a tool | task 31, v1 form (Q8) | full form when the typed sections return, after v1 |
| 16.2 a failed step leaves the previous version current | tasks 17, 31 | |
| 16.2 a clone boots and says hello within 10 s | task 31 | |
| 16.2 stopping deletes the clone | tasks 16, 31 | |
| GI-1 | v1 form, build verify only (task 31) | "each tool's verify passes in a run VM" in M2, which runs the agent's VM |
| GI-2 | not in v1 (custom bases deferred) | after v1 |
| GI-3 | build configuration and finished disk (tasks 6, 17, 31) | the "no workspace" half is trivial until M2 builds workspaces |
| GI-4 | the rebuild is skipped and the image is unchanged (task 31) | "a run, then a run" in M2 |
| GI-5, GI-6 | key and status halves (tasks 3, 5, 31) | "starts a build" and "the next run uses the new value" in M2 |
| GI-7 | tasks 7, 31 | |
| GI-8 | not in M1 | Isolated half in M2; Direct half after v1 |
| GI-9 | tasks 17, 23, 31 | |
| GI-10 | not in M1 | M2 (runs record their image, MC-13); scripted sessions are M8, outside v1 |
| GI-11 | cold form: two cold boots (task 31); kernel address layout not checked | warm half after v1 |
| GI-12 | logic (task 5) and command (task 31); "base update" step only with B3's optional base build | screen half in M6 |
| GI-13 | v1 form without pins (tasks 5, 31) | pin half after v1 |
| GI-14 | tasks 17, 31 | |
| MC-2 | build VMs, and the Rosetta clause (tasks 6, 31) | run VMs with the share in M2 |
| MC-5 | runs and builds (tasks 6, 21, 27, 31) | M3 puts policy behind the build network |
| NP-12 | object inspection and release guard (tasks 6, 21, 27) | M3 with `av-netstack` in front of every VM |
| S-2 | vsock parsers at unit level (tasks 2, 12, 13, 22) | M7 with a hostile root guest |
| A1 security test | task 31 | |
| S-8 | trivially true: no credential exists yet | M3 and M7 |
| S-10 | not in v1 (warm VMs) | after v1 |
| S-15 | not in M1: until M3 a build step reaches the internet freely | M3 |
| GU-1 | image half (task 30) | run half in M2 |
| GU-10 | managed-settings file half (task 30) | sensor half deferred with the sensor |
| 17.11 Golden Image rebuild after one apt package within 3 min | task 31 | |
| 17.11 cold run within 15 s | not in M1 | M2 |
| ADR 0007 disk thresholds for builds | tasks 7, 17, 20 | runs in M2 |
| B14, B15, B16, B18 | tasks 6, 8, 10, 11, 13, 16, 20, 30, 31, 32 | B16 for the gateway in M3 |
| B20, Claude Code by its native installer | tasks 10, 18, 30 | |
| Spec 8.2 Rosetta share and `image.rosetta` (no test id in spec 17) | tasks 3, 6, 11, 31 | build VMs only if the managing session changes the reading of section 9 |
| Spec 6.1 `imagebuilder.sb` | open gap: no sandbox, Debug builds only (Q16, task 18) | M3 |

## 11. Spikes 2 and 3

- **Spike 2 (file door)** is not needed for M1. Build VMs have no share (spec 8.2, L3198-3202; MC-2), and the run VM's share is M2. Spike 2 can still change M1's output: if the guest must see the Mac's files under another uid, the `agent` user of the base image changes, and the base is rebuilt once. Spike 2 also needs its own download now, since `base-hvc0.raw` is gone.
- **Spike 3 (credentials and Claude Code)** is not needed to build the base image: Claude Code's native installer and `claude --version` need no credential. The spike 3 brief still installs with `npm install -g`; B20 decides for the product. It can change the Claude Code pin, the managed settings (Q6), Node.js and the hosts that M3's build rules must allow (8.3 step 4, L3251-3252). Any of these means one base rebuild.
- Per ADR 0005 (change of order) and the handover (section 14), spike 2 runs before M2 and spike 3 before M2 and M3; M1 does not wait for either.

## 12. What this plan did not read

- Spec read in full: 8.1 to 8.12, 6.1 to 6.4, 7.1, 7.5, 7.7, 12.1, 12.3, 13.9 to 13.12, 14.3 to 14.5, 15.1 to 15.7, 16.1, 16.2, 17.6, 17.10, 17.11, 18.1 to 18.4. Read in part: 7.6, 7.8, 11.4 and 11.8 (the lines cited), 13.1, 13.4 (the image, run.vm and run.image rows), 14.1 and 14.2 (the image rows and errors), 17.1, 17.4 and 17.5 (the cases cited), 5.16 (the images, vm and advanced rows). Not read: sections 1 to 5 apart from those rows, 9, 10, 11 apart from the lines cited, 13.2, 13.3, 13.5 to 13.8, 17.2, 17.3, 17.7 to 17.9, 19, and the research proposal.
- Figures of the PDF were not opened (the 8.4 and 8.8 diagrams do not survive text extraction).
- Repository: the handover sections 1, 2, 12, 13 and 14 in full and the rest skimmed; the amendments and ADRs 0001, 0005, 0006, 0007 in full; the M0 plan in full; the spike 1 finding and scripts in full and its launcher by search only; the spike 2 brief and README in full and its code by search only; the spike 3 brief by search only. M0 code: the models, `IDs.swift`, `V1Defaults.swift`, the `VersionGate.swift` rows, the storage file list and `DataFolder.swift`, `Package.swift`, `project.yml`, the `Makefile` and the entitlements. The rest of the configuration and storage code was not read.
- Not read: Claude Code's documentation on the native installer. Its address, version argument, checksum source and download host are named unknowns, read before B2 (Q5).
- Not checked on the Mac: whether `VZVirtualMachineConfiguration.validate()` needs the entitlement; whether `kdomanski/iso9660` writes names cloud-init finds; the current sizes of the downloads in section 7.
