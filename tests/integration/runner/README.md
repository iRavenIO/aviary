# runner

`aviary-integration` runs the scenarios that need a real VM. A scenario is a Swift type that says
what it does and then does it.

## What is here

| Path | Content |
|---|---|
| `main.swift`, `RunnerCommand.swift` | Entry point and command line |
| `Scenario.swift`, `Guards.swift` | Protocol, `Catalog` list, dry run; VM gate, cache folders, disk and load checks |
| `Harness.swift`, `Run*Kit.swift`, `RunHost.swift` and other helpers | What the scenarios share |
| `SelfTest.swift`, `RunSelfTest.swift`, [`Tests/`](Tests/README.md) | Checks of the runner itself |
| `*Scenario.swift`, `*Scenarios.swift` | The scenarios |

## How to use it

```sh
swift run aviary-integration --list                      # boots nothing
swift run aviary-integration --dry-run run-shell         # steps and downloads; boots nothing
AVIARY_ALLOW_VM=1 make test-integration SCENARIO=smoke   # one real scenario
```

Exit codes: 0 passed, 1 failed, 64 refused or a wrong command line. The `run-*` scenarios need
`swift build --product aviary --product aviaryd` first. To write one, conform to `Scenario` (an
`info` of type `ScenarioInfo` and `run(_:)`), throw `ScenarioFailure` when a check fails, and add
it to `Catalog.all` in `Scenario.swift`.

## Scenarios

| Name | What it checks |
|---|---|
| `smoke` | Downloads and converts the Ubuntu image and boots it with the smoke seed |
| `build-base` | Builds the Claude Code base image and checks its contents |
| `boot-hello` | Boots the probe image three times and times `hello` against 10 s |
| `stop-deletes` | Stopping a VM deletes its clone; `keepVM` keeps it 24 hours |
| `vsock-a1` | The host connects in; a guest process without rights opens no channel |
| `two-boots` | Two cold boots differ in identity, not in disk |
| `seal-digest` | Sealed files refuse writes; the digest holds after 10 boots |
| `golden` | Golden image checks and status |
| `failures` | A failing build step, a cancel mid-step, a daemon killed mid-build |
| `status-sequence` | Image status through `aviary image status` |
| `retention` | Keeps two image versions while an old one is in use |
| `rebuild-timing` | Rebuild after one added apt package within 3 minutes |
| `rosetta` | `image.rosetta` gives run VMs the Rosetta share; x86-64 runs only there |
| `measure-boot` | Time to `hello` and heartbeat gaps with the Mac under load |
| `config-validate` | The framework accepts each role's VM configuration (no boot) |
| `run-version` | `claude --version` prints the pinned version; cold start timed |
| `run-shell` | A shell on a pty: commands, exit codes, Ctrl-C, signals |
| `run-resize` | A resize of the pty reaches the guest |
| `run-pipe` | Pipe mode returns a JSON line byte for byte, stderr apart |
| `run-workspace` | The agent edits, adds and deletes files; the project stays unchanged |
| `run-boundary` | What the agent may and may not do at the shared folder's edge |
| `run-stop` | `aviary stop` ends the run as Interrupted and removes the VM folder |
| `run-filter` | Terminal escape OSC 52 from the agent never reaches the pty |
| `run-attach` | Two terminals share a run; last resize wins; a fifth is refused |
| `run-cast` | `terminal.cast` records output and resize, no input, mode 0600 |
| `image-xpc` | `aviary image` build, status, list, logs and cancel while the daemon serves |
| `run-state` | Saved agent state comes back; a link does not; `--no-saved-state` |
| `gateway` | The run's gateway in allow-list and open mode, with its records |
| `run-hands-on` | Starts a daemon and a scratch project to try `aviary run` by hand |
| `run-checkpoint` | A run ends with a checkpoint and a change set; the project is unchanged |
| `run-apply-undo` | Changes are read, applied and undone; a later edit by the person is kept |
| `run-hostile-workspace` | Hostile entries are flagged or refused and never leave the project |
| `se1-share-visibility` | Changes on the Mac reach the guest: in place, new file, rename |
| `c9-access-session` | The agent asks for a host; the answer session opens it |
| `c9-access-deny` | The agent asks for a host; the answer deny keeps it shut |
| `r-root-once` | The agent asks for root; once runs one command and releases |
| `r-root-session` | The answer session keeps the root grant for the run |
| `r-root-deny` | The answer deny refuses root and it is not asked again |
| `f5-codex-chatgpt` | Codex answers through the gateway with the Mac's ChatGPT sign-in; no token in the VM |
| `e7-mac-sync` | Mac changes reach the VM; a conflict is shown; apply still works |
| `sk1-podman-spike` | Installs Podman and Compose in a run and prints measurements (temporary) |
| `spike-script` | Runs the script named by `AVIARY_SPIKE_SCRIPT` in a VM and copies results back |
| `sd1-desktop-ssh` | sshd in a run, reached from the Mac (temporary) |
| `k-containers` | Two Compose services in a run; a second run pulls from the shared cache |
| `w-direct` | A Direct mount run: files both ways, protected paths read only, path request |
| `d-desktop-ssh` | The Desktop run over ssh: two Mac folders, protected paths, sftp, wake |
| `sg1-browser` | A trial; it fails since the image holds the browser. Use `g-browser` |
| `g-browser` | The agent browser through the proxy: tabs, popups, downloads, cookies, lock |
| `run-task` | Tasks with nobody there: result, patch, refused calls and hosts, time limit; a stand-in model |
| `run-rosetta` | `image.rosetta` in a real run: an x86-64 program and an amd64 container run only with the key |
| `harbor-place` | The [Harbor place](../../../benchmarks/harbor/README.md) in a VM and two whole jobs. Needs `AVIARY_B1_PYTHON` and `AVIARY_B1_TASK` |

There is also `failures-child`, which `failures` starts and then kills.

## The daemon of a hosted scenario

A hosted scenario builds an app `Contents` folder of its own: `MacOS/aviaryd`, `Helpers/` and the
`Resources/` the daemon reads, copied as `project.yml` puts them in the bundle. It builds the base
image first, which takes about five minutes. With `AVIARY_IT_REUSE_BASE=1` it skips that build
when an earlier scenario built the base from the same guest, unit, templates and agent definition.
Set it only after one scenario or `build-base` has run at the present commit, because a change in
the image builder or the daemon does not change that check.

```sh
AVIARY_ALLOW_VM=1 AVIARY_IT_REUSE_BASE=1 make test-integration SCENARIO=run-shell
```

## The stand-in model of `run-task`

`run-task` uses no model, account or key. `make integration-build` builds `av-injector` a second
time with the tag `aviary_standin`, as `.build/go/av-injector-standin`, and only this scenario
copies it into its `Contents/Helpers`. That build answers every dial itself with the fixed replies
of [`gateway/internal/standin`](../../../gateway/internal/standin/README.md) and opens no
connection. The rest of the gateway is the product's. The scenario stores a fake key for each agent
in the login Keychain, under names that belong to its own root, and removes them at the end.
`AVIARY_IT_CASES=d,f` runs only those cases.

## Rules here

- A scenario's daemon makes items in the login Keychain: the browser data key, the seal keys and
  stored sign-ins. The runner deletes them at the end, also after a failure, and at the next start
  for a run that was killed (`TestRootKeys.swift`). It computes the exact names from the path of a
  scenario root and never lists the Keychain, so it cannot reach the items of an installed Aviary.
- A stand-in for a product part is another build that only a scenario copies. The product has no
  switch for it, and a test checks that `project.yml` does not name it.

- A scenario that boots refuses without `AVIARY_ALLOW_VM=1`. Data stays under `~/Library/Caches/`.

## Tests

`swift test --filter '^AviaryIntegrationRunnerTests\.'`
