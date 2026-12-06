# Review: removal of the "Preview build" banner

Verdict: REMOVAL IS CORRECT WITH CONDITIONS

Reviewed on 6 December 2026, read-only, against the uncommitted tree. Nothing was built or run.

## Answer to question 1: is the old statement still true?

No. Both halves of the statement are false for the build of today.

Where it came from: amendment C4 (`docs/v1-amendments.md:248-274`) and ruling S3
(`docs/plans/m6-plan.md:17`). The preview of commit 3295769 skipped the full gateway: "traffic
goes through the base netstack", no proxy, no credential injection, no policy. Commit a8c1818
(M3 wave C, the same day, after 3295769) put the gateway in the run path and set
`RunBanner.Network.thisBuild` to `.policy`. Commit 581cd9c had built the placeholder minter.

What the code does now, on every path I traced:

| Path | Evidence | Result |
|---|---|---|
| VM network device | `daemon/aviaryd/VM/LinuxConfig.swift:294-297` uses only `VZFileHandleNetworkDeviceAttachment`; `VM/ConfigInspection.swift:330-350` refuses any other attachment. No NAT or bridged attachment exists outside `spikes/`. | Gateway only |
| Who gets the socket | The daemon's one `VMManager` gets `BuildNetwork.attacher` (`Daemon/ForegroundCommands.swift:1021-1032`). Every VM gets a `RunGateway` (`VM/BuildNetwork.swift:233-271`). An unregistered VM gets allowlist mode and no rule (`BuildNetwork.swift:128-138`). | Gateway only |
| IPv6 and DNS | `gateway/internal/netstack/netstack.go:121` registers IPv4 and ARP only. DNS goes through `dnsgate`. | No bypass |
| Debug build | The only `#if DEBUG` branches pick root options, the XPC service name and the peer policy (`ForegroundCommands.swift:113`, `ServeTypes.swift:559`, `PeerPolicy.swift:41`). None touches the network or credentials. | Same as Release |
| Preview root | No code tests for `~/.aviary-preview`. The root only changes the Keychain scope (`LiveServeServices.swift:306-311`). | Same as real root |
| Run start and resume | One start path, `RunCoordinator.launch` (`Runs/RunCoordinator.swift:1231`), called from `drive` (`:1190`). Resume is a new run through `startRun` (`:318`). Secrets are read at `:1265`. | Gateway only |
| Keys in the guest | `Runs/LiveRunParts.swift:1491-1517` puts only a minted placeholder in the agent variable. `RunCoordinator.swift:2178` merges the placeholders last, so no other variable replaces one. The CLI passes only TERM, COLORTERM, LANG, LC_* (`cli/aviary/Run/RunSupport.swift:118-120`; daemon filter `RunCoordinator.swift:2154`). | Placeholders only |
| Linked sign-in (C53, C54) | The access token goes to the injector, never to the guest; refresh goes by the `set-credential` frame. | Host only |
| Both agents | The same code serves `claude-code` and `codex` (C59; F7b fix in 5dff619). | Same |
| Base and golden builds, image sessions | `Images/BuildNetworkPolicy.swift:18-19, 64-70`: always allowlist, open refused, no credential. Session check looks for credential files before the seal (`guest/linux/internal/clean/session.go:22-27`). | Gateway only |
| Kernel command line | EFI boot, no command line with data (`LinuxConfig.swift:283-285`). | Nothing |

Gaps that remain are user-chosen, not bypasses. See notes N1 to N4.

## Blockers

B1. The notice keys on the profile name, not on the network mode. It misses real open runs.

- `apps/Aviary/Features/Dashboard/DashboardPage.swift:47` passes `model.activeRuns.map(\.profile)`.
- The daemon stores `run.profile ?? "strict"` (`daemon/aviaryd/Runs/LiveRunParts.swift:1128`),
  separately from `networkMode` (`:1132`).
- So these open runs show no notice:
  - `run.network.mode: open` in a config file with no `run.profile`;
  - `aviary run -n open` or `--net open` (`cli/aviary/Run/RunCommand.swift:59-63, 760`);
  - a live switch to open (amendment C17; `LiveServeServices.swift:855-860` reports
    `networkModeChangeable: true`).
- `RunSummary` has no network mode (`shared/AviaryKit/Sources/AviaryKit/XPC/RunTypes.swift:189-225`).
- The other way round, a run with profile `open-network` and a later `network.mode: allowlist`
  shows a false notice.

How bad: medium. The keys half holds in open mode (C12). But this notice now replaces a warning
that was always shown, and open mode is how the owner works today (C12, C17). The fix is cheap:
add the effective network mode to `RunSummary`, from `Run.networkMode` and the last mode change
(`LiveServeServices.swift:880-889` already reads it), and test `mode == .open`.

B2. The rule behind the banner is not changed in the decision record.

- C4 says the first screen states the missing promise (`docs/v1-amendments.md:265-267`). S3 says
  the notice is always visible (`docs/plans/m6-plan.md:17`).
- The project rules say a decision is never reopened silently. Add an amendment that retires
  the C4 rule and S3, with commit a8c1818 as the reason.
- The same false words stay in `README.md:25-26`, `docs/owner-test-plan.md:174-175` and
  `docs/plans/roadmap.md:166`. Change them in the same commit.

## Should fix

S1. "Try again" can boot out another copy's daemon.

- The app gives up with `.otherCopy` (`apps/Aviary/Core/Sources/DaemonRetry.swift:50`) and shows
  "Try again" (`apps/Aviary/Features/Shell/ServiceNotice.swift:49-55`).
- `retryService` (`AppModel.swift:386`) calls `supervisor.start()`. `startLocked` boots out any
  loaded job, whoever owns it (`DaemonSupervisor.swift:121-122`).
- Result: one click stops the other copy's daemon and its runs. The app launch did this before;
  the button now invites it right after the message names the other copy.
- Fix: in `retryService`, when `jobOwner()` is `.other`, do not start; say what to do instead.
  Or have `startLocked` refuse to take over a job of another program unless asked.

S2. The retry can go on for ever.

- `DaemonRetry.failed` keeps trying when the job is loaded and `runs` is nil
  (`DaemonRetry.swift:51-57`). It also keeps trying when the daemon runs but hangs.
- `daemonFailed` (`AppModel.swift:418-428`) treats every error alike. A daemon that answers
  `hello` but fails `listRuns` or `imageList` (`AppModel.swift:489-491`), or answers with a
  refused protocol, leaves the app on "Starting" with a spinner for good.
- There is no spin: the pause is 1, 2, 4, then 5 seconds. Add a cap on attempts (for example
  12, about a minute) and give up on errors that are not "no connection".

S3. Each failed poll runs `launchctl print` (`DaemonSupervisor.swift:228-234`), also after the app
gave up, at the run interval. It is cheap, but stop it once the state is `.unreachable` until
"Try again".

## Notes

N1. `run.env` values pass to the guest as written (`RunCoordinator.swift:2159`). A person who
puts a token there puts it in the VM. Placeholders still win on the same name.

N2. Further folders (C38) and files given to a run (C34) may hold credential files such as
`~/.codex/auth.json` or `~/.ssh`. `ForbiddenFolders` forbids only the home folder itself, its
ancestors, the config and data roots and system folders (`daemon/aviaryd/Workspace/ShareRoot.swift:9-31`).
On a preview daemon the real `~/.aviary` is not in the list. This is a choice of the person,
not a bypass, but the notice text "your keys stay on this Mac" should not be read as covering it.

N3. Bypass hosts (C43) are raw tunnels with metadata records only. No credential is injected,
so no key leaks, but "Aviary records it" is metadata only there.

N4. A Debug build accepts any XPC peer of the same user (`PeerPolicy.swift:41-45`). Release
checks the signature. This does not let a secret reach the VM, but it is a real difference
between the preview and v1 that no banner names.

N5. `direct` and `full-access` are refused by the version gate
(`daemon/aviaryd/Config/Meaning/VersionGate.swift:231-237`). Their entries in
`OpenNetworkNotice.openProfiles` are harmless but cannot match today.

N6. Retry tasks: `startPolling` starts one task only (`AppModel.swift:458`), holds `self` weakly,
and `retryService` reuses it. No leak found.

N7. `NoticeCard` previews still use the title "Preview build"
(`apps/Aviary/DesignSystem/Components/NoticeCard.swift:66, 74`). Preview code only.
