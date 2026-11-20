# Owner's test plan

What the owner should check by hand, step by step, with the expected result. The managing
session keeps this file up to date after each milestone. Automated checks are not repeated
here; one command runs them all. Each section ends with what nobody has verified yet.

Run every command from the repository root. Nothing here touches the real `~/.aviary`, because
the command line takes `--root` in Debug builds.

## 0. Before you start

| Step | Command | Expected |
|---|---|---|
| 0.1 | `git status --short && git log --oneline -1` | Clean tree; the commit named in `docs/HANDOVER.md` section 14 |
| 0.2 | `df -g / \| tail -1` | At least 15 GB free |
| 0.3 | `make m0-gate` | Ends with `m0-gate: passed`, exit 0 (about 5 minutes) |

## 1. M0, foundations

### 1.1 The app shell

| Step | Do | Expected |
|---|---|---|
| 1.1.1 | `open .build/render` | Six images: sidebar, empty Runs page and menu bar popover, each in dark and light. Text is readable; nothing overlaps. Text fields show as a yellow box: that is a limit of off-screen drawing, not a fault |
| 1.1.2 | `open .build/xcode/Build/Products/Debug/Aviary.app` | A window with the sidebar and an empty Runs page. A menu bar icon with a popover |
| 1.1.3 | Switch macOS between dark and light (System Settings, Appearance) | The window follows. Colours stay readable. Note any pair that is hard to read: 13 colour pairs are known to miss the contrast ratio (decision due before M6) |

### 1.2 The `aviary config` command

Make a scratch root first:

```bash
R=$(mktemp -d) && cp -R tests/fixtures/config/loader/valid/. "$R" && A=.build/debug/aviary && echo "$R"
```

| Step | Command | Expected |
|---|---|---|
| 1.2.1 | `$A config path --root "$R"` | Prints a path below `$R`; a note says no project is recorded for this folder |
| 1.2.2 | `$A config validate --root "$R"; echo $?` | Errors that the fixture's project folders do not exist, exit 78. This is correct: the fixture names folders that are not on this Mac |
| 1.2.3 | `$A config validate "$R/config.yaml" --root "$R"; echo $?` | `No problems in ...`, exit 0 |
| 1.2.4 | `$A config show --effective --origins --root "$R" \| head -20` | One line per key, each ending with where the value comes from |
| 1.2.5 | `EDITOR=vi $A config edit --global --root "$R"`, change `cpus` to `abc`, save and quit | An error with file, line, column and a hint, then "Edit again?". Answer `n`: your text is kept and its path printed; `$R/config.yaml` is unchanged |
| 1.2.6 | `$A config show --agent codex --root "$R"; echo $?` | Refused as not available in this version, exit 64 |
| 1.2.7 | `printf 'schema: 2.0\nkind: Global\n' > "$R/config.yaml"; $A config validate --root "$R"; echo $?` | Refused: a newer schema, exit 78 |

### 1.3 Not verified by anyone yet

- The app in a real window (1.1.2 and 1.1.3 are the first time).
- `config edit` with a real editor.
- The loader's refusal of a symbolic link on a real disk (tests use a fake file system; the
  store's real-disk test covers the shared code).

## 2. Decisions the managing session made while you were away

These are recorded where they belong; this list is for you to confirm or change.

| Decision | Where |
|---|---|
| CLI exit statuses follow spec 14.2 (0, 64, 70, 78) | `docs/plans/m0-plan.md` task 30 |
| M1: eleven rulings on open questions, and five later ones | `docs/plans/m1-plan.md` section 1 |
| Build VMs get no Rosetta share (MC-2 read strictly) | same |
| The Ubuntu signing key fingerprint is checked by the managing session from two sources; please confirm it | ADR 0008 (filled in at approval point D1) |

## 3. M1, Linux VM and images

State on 20 November 2026: the code is built and `make m1-gate` passes, but no VM has been booted. The steps below are what you can check now. The steps on real VMs are added after the managing session has run approval points B1 to B3.

| Step | Command | Expected |
|---|---|---|
| 3.1 | `make m1-gate` | Ends with `m1-gate: passed`, exit 0 (about 15 minutes; it builds a Release `aviaryd` and fuzzes six parsers for 30 seconds each) |
| 3.2 | `.build/debug/aviary-integration --list` | 15 scenarios; 14 say "boots VMs" |
| 3.3 | `.build/debug/aviary-integration boot-hello; echo $?` | Refuses: it boots VMs only with `AVIARY_ALLOW_VM=1`; exit 64 |
| 3.4 | `gpg --show-keys --with-fingerprint imagebuilder/keys/ubuntu-cloud-images.asc` | `D2EB 4462 6FDD C30B 513D 5BB7 1A5D 6C4C 7DB8 7C81`, `UEC Image Automatic Signing Key <cdimage@ubuntu.com>`. Compare it with the cloud image key on Ubuntu's security FAQ page (`wiki.ubuntu.com/SecurityTeam/FAQ`). This is the one check only you can close |
| 3.5 | `ls .build/xcode/Build/Products/Debug/Aviary.app/Contents/Helpers` | `aviary`, `avx-imagebuilder`, `av-netstack` |

Not verified by anyone yet: every boot, the base image build, the guest on real Linux, the vsock channels on a real VM, the build network, Rosetta in a run VM, cloud-init reading the seed, and all timings.

## 4. M2 and later

Added as each milestone is built.
