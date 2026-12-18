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

State on 27 November 2026: `make m1-gate` passes, and the managing session ran every VM scenario on real VMs (13 of 13 passed, under load). Steps 3.1 to 3.5 boot nothing. Steps 3.6 to 3.9 boot real VMs on your Mac.

| Step | Command | Expected |
|---|---|---|
| 3.1 | `make m1-gate` | Ends with `m1-gate: passed`, exit 0 (about 15 minutes; it builds a Release `aviaryd` and fuzzes six parsers for 30 seconds each) |
| 3.2 | `.build/debug/aviary-integration --list` | 15 scenarios; 14 say "boots VMs" |
| 3.3 | `.build/debug/aviary-integration boot-hello; echo $?` | Refuses: it boots VMs only with `AVIARY_ALLOW_VM=1`; exit 64 |
| 3.4 | `gpg --show-keys --with-fingerprint imagebuilder/keys/ubuntu-cloud-images.asc` | `D2EB 4462 6FDD C30B 513D 5BB7 1A5D 6C4C 7DB8 7C81`, `UEC Image Automatic Signing Key <cdimage@ubuntu.com>`. Compare it with the cloud image key on Ubuntu's security FAQ page (`wiki.ubuntu.com/SecurityTeam/FAQ`). This is the one check only you can close |
| 3.5 | `ls .build/xcode/Build/Products/Debug/Aviary.app/Contents/Helpers` | `aviary`, `avx-imagebuilder`, `av-netstack` |

### 3.1 Real VMs

Before you start: at least 15 GB free, and a quiet Mac if you can. The runner refuses to boot when the 1-minute load is above the CPU count (8); add `AVIARY_LOAD_WARN_ONLY=1` to boot anyway and have the load recorded. The runs use `~/Library/Caches/aviary-m1` only. The Ubuntu image (592 MB) is already there; a base image is built on first use.

| Step | Command | Expected |
|---|---|---|
| 3.6 | `AVIARY_ALLOW_VM=1 make test-integration SCENARIO=smoke` | `smoke: passed`. The Ubuntu image passes its signature and checksum checks and a VM says hello (the managing session measured 7.3 s) |
| 3.7 | `AVIARY_ALLOW_VM=1 make test-integration SCENARIO=build-base` | `build-base: passed` in about 2 minutes (target 10). The line `base-checks` shows `claude.version=2.1.332`, the pinned SHA-256 twice, `agent.uid=1000` |
| 3.8 | `AVIARY_ALLOW_VM=1 make m1-integration` | Ends with `m1-integration: passed`, 13 scenarios, about 25 minutes and about 70 boots. Needs Rosetta installed on the Mac for the last scenario |
| 3.9 | `ls ~/.aviary "$HOME/Library/Application Support/Aviary"` | Both say "No such file or directory": no run touched the real folders |

To free the disk afterwards (about 60 GB of sealed images, which are read-only and flagged immutable):

```bash
chflags -R nouchg ~/Library/Caches/aviary-m1/images && chmod -R u+w ~/Library/Caches/aviary-m1/images && rm -rf ~/Library/Caches/aviary-m1/images ~/Library/Caches/aviary-m1/aviary.sqlite* ~/Library/Caches/aviary-m1/{vms,work,blobs,logs,projects}
```

What the managing session measured on 27 November 2026, with the load between 2.9 and 9.6 on 8 CPUs:

| What | Measured | Target |
|---|---|---|
| Base image build | 109 s, 2.65 GB | 600 s, 8 GB |
| Hello after the start of a clone | 3.2 to 4.0 s over 25 boots | 10 s |
| Project image with apt, Lua from source and shfmt (GI-1) | 74 s | none |
| Rebuild after one apt package is added | 73 s | 180 s |
| Digest of a sealed image after 10 boots | unchanged | unchanged |

Not verified by anyone yet: the timings on a quiet Mac; boot timing under a set load (task 32, optional); a run VM with a workspace, a terminal or Claude Code started in it (M2); any network policy (M3). The build network in these runs is the Debug relay with no policy.

## 4. M2, the run path

### 4.1 Automated runs on real VMs

| Step | Command | Expected |
|---|---|---|
| 4.1.1 | `df -g / \| tail -1` | At least 15 GB free |
| 4.1.2 | `swift build --product aviary --product aviaryd` | Ends without an error |
| 4.1.3 | `AVIARY_ALLOW_VM=1 AVIARY_LOAD_WARN_ONLY=1 scripts/test-wrap.sh make m2-integration` | Every run scenario ends with exit 0 (about 35 minutes; each scenario builds the base image again) |

What the eight scenarios cover: `run-version` (Claude Code prints its pinned version),
`run-shell` (exit codes, Ctrl-C, death by a signal), `run-resize`, `run-pipe` (bytes through
stdin and stdout unchanged), `run-workspace` (the project is never changed; FS-2, FS-16),
`run-boundary` (FS-1, FS-5, FS-6, FS-7, FS-10, FS-12), `run-stop`, `run-filter` (S-7).

### 4.2 A run by hand, in a real terminal

The automated scenarios use a pty made by the test runner. Nobody has yet used a run in a real
terminal window. This set-up starts a scratch daemon and a scratch project; it never touches
the real `~/.aviary`.

| Step | Do | Expected |
|---|---|---|
| 4.2.1 | Terminal A: `AVIARY_ALLOW_VM=1 AVIARY_LOAD_WARN_ONLY=1 "$(swift build --show-bin-path)/aviary-integration" run-hands-on` | After about 3 minutes it prints "Ready" and waits |
| 4.2.2 | Terminal B: `.build/hands-on-aviary run` | The banner lines on stderr, then a bash prompt as user `agent` inside the VM, in under 15 seconds |
| 4.2.3 | `ls; cat notes.txt` | `README.md` and `notes.txt`; three lines |
| 4.2.4 | `stty size`, then resize the window, then `stty size` again | The second size is the new size of the window |
| 4.2.5 | `less notes.txt`, then `q`; `vi notes.txt`, type, `:wq` | Full-screen programs draw correctly and leave the screen clean |
| 4.2.6 | Paste a text of several lines at the prompt | It arrives complete and in order |
| 4.2.7 | `sleep 30`, then Ctrl-C | The sleep ends; the shell stays |
| 4.2.8 | `echo x > new.txt; exit 3` | The result line names the output folder. `echo $?` in terminal B prints 3. The scratch project has no `new.txt`; the output folder has it |
| 4.2.9 | Terminal B: `.build/hands-on-aviary run`; in a third terminal `.build/hands-on-aviary ps`, then `.build/hands-on-aviary stop <run id>` | `ps` lists the run; after `stop` the run in terminal B ends and exits 130 |
| 4.2.10 | Close the terminal window during a run | The run ends as Interrupted; `ps` shows no running run |
| 4.2.11 | `touch .build/hands-on.stop` | Terminal A ends; no `aviaryd` process stays: `pgrep -fl "aviaryd serve"` prints nothing |

For Claude Code in place of bash, start step 4.2.1 with `AVIARY_HANDS_ON_AGENT=real` in front.
Claude Code then starts in the VM and shows its first screen. It cannot sign in yet: the
gateway and the credentials are M3. Check only that the screen draws, that focus and paste
work, and that Ctrl-C twice leaves it.

If a runner is killed and leaves a daemon behind, the next run scenario removes it. By hand:
`launchctl print gui/$(id -u) | grep com.iraven.aviary.test` shows such a job, and
`launchctl bootout gui/$(id -u)/<label>` removes it.

### 4.3 Known limits of the preview

- One argument of `aviary run -- ...` may hold at most 1,024 bytes. A longer prompt goes
  through standard input.
- The output folder of a run holds up to eight empty folders (`node_modules`, `.venv`, `venv`,
  `target`, `.gradle`, `DerivedData`, `__pycache__`, `.pytest_cache`). They are the covers of
  the VM-local folders (spec 9.4). The review view of M4 hides them.
- Dependency folders start empty in every run. A VM-local folder below the root of the project
  is not covered: it is simply absent in the VM.
- The run VM has the Debug relay as its network, with no policy (M3).

### 4.4 Not verified by anyone yet

- Everything in 4.2: a real terminal window, full-screen programs, paste, closing the window,
  Claude Code's own screen.
- The shim (`aviary shims install`) in a real login shell; it is tested only in a scratch home.
- FS-8 and the root half of FS-10.
- A Release or Xcode build of the run path: `project.yml` lacks the run modules and the team
  identifier (M11).
- Timings on a quiet Mac. Every run so far was measured under load.
- 11 old `aviaryd-*.ips` crash reports from earlier development lie in
  `~/Library/Logs/DiagnosticReports`. They are outside the repository, so they were left.

## 5. The preview app (M6 part a)

Every run of the preview goes through its gateway, and your keys stay on this Mac: the VM
gets only placeholders. The Dashboard warns while a run has an open network (amendment C61).

The preview is an unsigned Debug build. It uses `~/.aviary-preview` and
`~/Library/Application Support/Aviary Preview`, never the folders of a later release.

### 5.1 Before you start

- At least 13 GB free on the disk. The first base image build downloads the Ubuntu image
  (592 MB) and the agent's packages, and takes about two to four minutes.
- Build and open the app:

```sh
make app
open .build/xcode/Build/Products/Debug/Aviary.app
```

### 5.2 Steps

| # | Do | Expect |
|---|---|---|
| 1 | Open the app. | A window on Dashboard and a menu bar item. No "Preview build" notice; an "Open network" notice shows only while a run has an open network (C61). The background service row says it is running within about 10 seconds. |
| 2 | Look at the sidebar. | Dashboard, Runs, Images, Settings, then "COMING SOON": Review, Timeline, Gateway. |
| 3 | Open Review, Timeline and Gateway. | Each shows "Coming soon", a few sentences, and no button, field or list. |
| 4 | On Dashboard or Images press "Build base image". | The build output appears line by line. The service row says a build is going. At the end the base image is "Ready" with a size and a date, and the service is running again. |
| 5 | Press "Build base image" again and then "Cancel". | The build stops, the page says it was cancelled, the service comes back, the old image is still "Ready". |
| 6 | On Dashboard press Copy beside the command. In Terminal go to a project folder, paste, and press Return (`~/.aviary-preview/bin/aviary run`). | Claude Code starts in the terminal, as in section 4.2. The first run of a project builds its project image first. |
| 7 | Look at Runs while the run is going. | The run is in the list as running within about 2 seconds. Selecting it shows its details at the right. |
| 8 | Right-click the run, choose Stop. | The run ends in the terminal and the list shows it as stopped within a few seconds. |
| 9 | Right-click an ended run, choose "Show Output Folder". | Finder opens the run's output folder with the changed files. |
| 10 | While a run is active, press "Build base image". | The app refuses and says a run is active. Nothing is stopped. |
| 11 | Open Settings. | The path of `config.yaml`, the data folder, the free disk space with the thresholds, and the versions. Nothing can be edited. |
| 12 | Click the menu bar item. | "Aviary, n active", the active runs, Open, Refresh, Settings, Quit. Settings opens the window on the Settings page. |
| 13 | Quit the app (menu bar item, or Command-Q). | The app closes within about 25 seconds. Then `launchctl list \| grep aviary` prints nothing and `pgrep -lf aviaryd` prints nothing. |
| 14 | Open the app again, start a run, and quit while it is going. | The run ends, the app closes, and nothing is left as in step 13. |

### 5.3 If something is left behind

A crash of the app, or `kill -9`, leaves the background service registered. The next launch
of the app removes it by itself. To remove it by hand:

```sh
launchctl list | grep com.iraven.aviary.preview
launchctl bootout gui/$(id -u)/<the label printed above>
```

To remove everything the preview stored (images, runs, settings), quit the app and run the
lines below. Finished images are sealed against change, so a plain delete in Finder or with
`rm` fails with "Operation not permitted" until the seal is cleared:

```sh
chflags -R nouchg "$HOME/Library/Application Support/Aviary Preview"
rm -rf "$HOME/Library/Application Support/Aviary Preview" "$HOME/.aviary-preview"
```

### 5.4 What the managing session tried

With the folders under `~/Library/Caches/aviary-m6-trial`, on real VMs, on 2 December 2026:

- The app's binary started the background service through launchd; the wrapper answered
  `aviary ps`.
- A base image build through the same code the button calls: 187 seconds with the download,
  the image ready, the service back.
- `aviary run -- --version` through the wrapper printed Claude Code's version from the VM.
- A run was listed as running and ended by `aviary stop`.
- Quit by `kill` (SIGTERM), with no run and during a run: the app was gone in 1 second, with
  no launchd job and no process left; the run ended.
- A base image build cancelled by SIGTERM: the build ended in 1 second, nothing was left, the
  earlier image stayed current.
- The pages as pictures: 30 PNGs from the render tests (`.build/render` after
  `make test-xcode`), dark and light.

### 5.5 Not verified by anyone yet

- Every click: the buttons, the menus, the sidebar, the menu bar item, Command-Q. The managing
  session cannot click. The Stop of the Runs page and the Cancel of a build were tried only
  through the code below the buttons.
- The real window on a real screen, in dark and light. There is no screenshot of it.
- The default folders `~/.aviary-preview` and `~/Library/Application Support/Aviary Preview`.
  The trial used other folders, so that it left nothing behind.
- The app opened from Finder or with `open` (the trial started the binary from a shell).
- Logout and restart of the Mac while the app is open.
- Known and left: two copies of the app at once disturb each other; a preview folder with a
  space in its path gives a Dashboard command that must be quoted by hand.

## 6. M2b, waves A and B: attach, recording, pauses, folder access

Plan and rulings: `docs/plans/m2b-plan.md` (T1 to T13). Reviews: `docs/plans/m2b-review-a.md`
and `docs/plans/m2b-review-b.md`.

### 6.1 Automated runs on real VMs

| Step | Command | Expected |
|---|---|---|
| 6.1.1 | `df -g / \| tail -1` | At least 15 GB free |
| 6.1.2 | `swift build --product aviary --product aviaryd` | Ends without an error |
| 6.1.3 | `AVIARY_ALLOW_VM=1 AVIARY_LOAD_WARN_ONLY=1 scripts/test-wrap.sh make m2b-integration` | `run-attach` and `run-cast` end with exit 0 (about 10 minutes) |

What they cover: `run-attach` (a second terminal joins a run and sees no earlier output; input
and output reach both; the last resize wins; a fifth terminal is refused with exit 69; an
attached terminal that is hung up leaves alone with exit 129 and the run goes on; every terminal
exits with the run's code; an attach after the end is refused) and `run-cast` (the recording
`runs/<id>/terminal.cast`: mode 0600, asciicast version 2, output and resize events only, a
line typed without echo is nowhere in the file).

### 6.2 Attach by hand

Use the set-up of 4.2 (steps 4.2.1 and 4.2.2), so that a run is open in terminal B.

| Step | Do | Expected |
|---|---|---|
| 6.2.1 | Terminal C: `.build/hands-on-aviary ps`, then `.build/hands-on-aviary attach <run id>` | No banner and no earlier output. Press Return: a prompt appears |
| 6.2.2 | Type `echo hello` in terminal C | The line and its output show in terminals B and C |
| 6.2.3 | Resize the window of terminal C, then `stty size` | The size of terminal C's window. Terminal B may now wrap wrongly; that is expected (the last resize wins) |
| 6.2.4 | Close the window of terminal C | The run in terminal B goes on: `echo still` answers |
| 6.2.4b | Note: Ctrl-D typed in an attached terminal is input for the shell, as in any terminal, and ends the run for everyone | |
| 6.2.5 | Attach again in a new terminal C, then press Ctrl-C there during `sleep 30` | The sleep ends in both; both terminals stay |
| 6.2.6 | Open three more terminals with `attach`, then a fifth | The fifth prints that the run has its 4 terminals and exits 69 |
| 6.2.7 | Terminal B: `exit 3` | Every terminal ends; `echo $?` prints 3 in each |
| 6.2.8 | `.build/hands-on-aviary attach <the same run id>` | Refused with a sentence; exit 70 |

### 6.3 The recording

| Step | Do | Expected |
|---|---|---|
| 6.3.1 | After a run of 6.2, find the file: `find "$TMPDIR" ~/Library/Caches -name terminal.cast 2>/dev/null \| tail -1` | One file per run, in `runs/<run id>/` of the scratch data folder |
| 6.3.2 | `stat -f '%Lp' <file>`; `head -1 <file>` | `600`; a JSON line with `"version": 2` |
| 6.3.3 | Optional, if `asciinema` is installed: `asciinema play <file>` | The session plays back. Nothing in Aviary plays it before M5 |
| 6.3.4 | In a run, type `read -s X`, then a word, then Return; end the run; `grep -c <the word> <file>` | `0`. Input is never recorded. A password that a program prints is recorded, since the file holds the unfiltered output |

### 6.4 Sleep and wake (owner only)

The managing session never puts the Mac to sleep. Nothing below has been tried.

| Step | Do | Expected |
|---|---|---|
| 6.4.1 | Start a run as in 4.2. Type `date` | A time |
| 6.4.2 | Apple menu, Sleep. Wait one minute. Wake the Mac | The terminal is as it was |
| 6.4.3 | Type `date` again; in another terminal `.build/hands-on-aviary ps` | The shell answers. The run is Running, not Paused and not Failed |
| 6.4.4 | Look at the daemon log in the results folder that terminal A printed | A line for the sleep (the VM paused) and one for the wake (resumed), no heartbeat failure |
| 6.4.5 | Close the lid for ten minutes during a run, then open it | As 6.4.3 |

### 6.5 Folder access (owner only)

macOS asks once per app before a program reads Desktop, Documents or Downloads. The managing
session cannot answer that prompt and has never seen it for Aviary.

| Step | Do | Expected |
|---|---|---|
| 6.5.1 | Make a project in `~/Documents/aviary-probe` with one file, then run `aviary run` there through the preview's command (section 5) | macOS may ask for access to Documents. Note the name of the program in the prompt: that name is needed for the installer notes |
| 6.5.2 | Answer "Don't Allow", run again | No VM boots. The run is refused with a sentence that names the folder and System Settings, Privacy & Security, Files and Folders; exit 69 |
| 6.5.3 | Grant access in System Settings, run again | The run starts |
| 6.5.4 | Delete `~/Documents/aviary-probe` | |

### 6.6 The tracked-file warning

| Step | Do | Expected |
|---|---|---|
| 6.6.1 | In a scratch git project: `echo X=1 > .env; git add -f .env; git commit -m probe`, then `aviary run` | The banner warns that `.env` is tracked now and excluded from the VM, with the count |
| 6.6.2 | In the VM: `ls -a` | No `.env` |

### 6.7 The login service (owner only, later)

The wrapper around `SMAppService` and the plist are built and tested with a fake. A real
registration adds a login item and needs a signed Release build, so it waits for M11. Nothing
to test now.

### 6.8 Not verified by anyone yet

- Everything in 6.2 to 6.6 by hand. `attach` ran only on the test runner's ptys.
- A real sleep and wake, and the live power-event source at all: the tests drive a fake source.
- A disk that fills during a run on a real VM (the pause for low disk); tested with fakes.
- The macOS folder prompt, and which program it names.
- A real `SMAppService` registration.
- A terminal that falls 4 MiB behind on a real VM, and the 64 MiB cut of a recording.
- Attach from the app: no screen calls it before M6 part b.

## 7. M2b, wave C: image commands and saved agent state

Plan and rulings: `docs/plans/m2b-plan.md` (T14 to T18). Reviews: `docs/plans/m2b-review-c.md`,
`docs/plans/m2b-review-c2.md` and `docs/plans/m2b-review-c3.md`.
Amendment C7 in `docs/v1-amendments.md`.

### 7.1 Automated runs on real VMs

| Step | Command | Expected |
|---|---|---|
| 7.1.1 | `df -g / \| tail -1` | At least 15 GB free |
| 7.1.2 | `AVIARY_ALLOW_VM=1 AVIARY_LOAD_WARN_ONLY=1 scripts/test-wrap.sh make m2b-integration` | `run-attach`, `run-cast`, `image-xpc` and `run-state` end with exit 0 (about 25 minutes) |

What the two new ones cover:

- `image-xpc`: `aviary image build` in a project without an image section builds nothing, says
  so and exits 0. With an image section it builds version 1 and prints the build log.
  `image status`, `image list` and `image logs` show the build. A second build builds nothing.
  A run then sees the file the build step wrote. An interrupt (Ctrl-C) of a slow build exits 130
  and leaves no build in progress and no run.
- `run-state`: a first run writes files below `~/.claude/projects`. The daemon keeps them in one
  file `projects/<project-id>/agent-state/claude-code/state.bin` with mode 0600. Files beside the
  saved folders and symbolic links are not kept. A second run finds the files with their modes
  and prints "Saved agent state restored". A run with `--no-saved-state` starts empty and leaves
  the stored state untouched. A fourth run finds the state of the second run again.

### 7.2 Image commands by hand

Use the set-up of 4.2: terminal A runs `run-hands-on` and waits; type the commands below in
terminal B. The wrapper `.build/hands-on-aviary` runs the built `aviary` in the scratch project
against the scratch daemon. The agent there is bash.

| Step | Do | Expected |
|---|---|---|
| 7.2.1 | `.build/hands-on-aviary image status` | A status that is not "Ready", and no version |
| 7.2.2 | `.build/hands-on-aviary image build` | "Nothing was built" and exit 0, because the project has no image section |
| 7.2.3 | Find the project's file with `find ~/Library/Caches/aviary-m2-run-hands-on-* -name config.yaml` and add at its end an image section: `image:`, below it `  steps:`, then `    - name: mark`, `      timeout: 2m`, `      run: echo hello > /etc/mark` | The file is saved |
| 7.2.4 | `.build/hands-on-aviary image build` | The build log scrolls by; exit 0 |
| 7.2.5 | `.build/hands-on-aviary image status` | "Status: Ready" and a "Version:" line |
| 7.2.6 | `.build/hands-on-aviary image list` | "Base images" and one line for the project |
| 7.2.7 | `.build/hands-on-aviary image logs` | The whole log of the last build |
| 7.2.8 | Change the step to something slow, run `.build/hands-on-aviary image build`, press Ctrl-C | Exit 130; `.build/hands-on-aviary image status` shows no build in progress soon after |

Known limits:

- `image list` shows the current version of each project only. Every version, and removing one,
  wait for M6 part b.
- A build that a run waits for is not stopped by Ctrl-C in `image build`. The command says "the
  build goes on for a run" and exits 130.
- After a cancelled build `image status` reads "Build failed" until the next build. The earlier
  version stays usable.

### 7.3 Saved agent state by hand

| Step | Do | Expected |
|---|---|---|
| 7.3.1 | `.build/hands-on-aviary run`, then `mkdir -p ~/.claude/projects/t && echo one > ~/.claude/projects/t/a.txt && exit` | The run ends with exit 0 |
| 7.3.2 | `.build/hands-on-aviary run`, then `cat ~/.claude/projects/t/a.txt` | "one". Before the prompt the banner says "Saved agent state restored: <size>, saved <time>." |
| 7.3.3 | `.build/hands-on-aviary run --no-saved-state`, then `ls ~/.claude/projects` | Empty or missing. After the run the stored state is unchanged (7.3.2 works again) |

The bash agent of the scratch set-up keeps the same folders as Claude Code:
`~/.claude/projects` and `~/.claude/todos`. A saved state of the real Claude Code agent needs a
key and waits for M3.

Limits of the saved state: 20,000 files, 64 MiB per file, 256 MiB in all, 1,024 bytes per path.
What goes past a limit is left out and the run says so in a note before its result line. Files
with several hard links, files that the agent user does not own and files on another file system
are left out. A run whose restore failed does not save. When the guest could not put the files
back, the stored state is set aside as `state.bad` beside `state.bin` and the next run starts
without a state; when the transfer itself failed or took too long, the stored state is kept.

### 7.4 Not verified by anyone yet

- Everything in 7.2 and 7.3 by hand.
- The limits of the saved state on a real VM (too many files, a file that is too large). Tested
  with fakes and in the guest's unit tests.
- A cancel of a build that a run waits for, on a real VM. Tested with fakes.
- A daemon that stops in the middle of a state save, and the sweep of leftover files at the next
  start, on a real VM. Tested in unit tests.
- A saved state from the real Claude Code agent: it needs a key (M3).
- The last fixes (ruling T18) had the manager's checks and the real runs, but no review of
  their own.
- A restore that fails on a real VM, and the `state.bad` file it leaves. Tested with fakes.
- A stop of a run with a large saved state (the terminal waits up to 75 seconds for the end).

## 8. M3: the gateway

Built (waves A to C). The plan with its rulings is `docs/plans/m3-plan.md`. Every run and every
build now reaches the network only through Aviary's gateway.

### 8.0 What to try by hand

Use a Debug build and a root of its own, as in section 5. Each step names the expected result.

1. `aviary credential list`: prints "No credentials." with the command to add one. No secret
   is ever printed.
2. `aviary credential set anthropic`: asks for the key with no echo and stores it in the login
   Keychain. `aviary credential list` then shows the slot with "stored" in the Secret column.
   This is the first real Keychain write (see 8.3 point 2).
3. Build the base image. Expected: it ends Ready. The build log shows the steps `base.node`,
   `agent.install` and `agent.verify` after the packages.
4. In a project with `run.network.mode: allowlist` and one rule for a host, run a shell agent
   and `curl` the allowed host (200), another host (403 with a text that starts "Aviary
   blocked this request") and `http://192.168.1.1/` (no answer).
5. Allow during a run has no command and no screen yet: the daemon call exists and the app
   will use it in a later milestone. Nothing to try by hand here.
6. Run Claude Code with the key from step 2 and give it a prompt (task 23). Expected: it
   answers; the key is nowhere in the VM (`env`, `~/.claude.json` hold a placeholder only).
7. `aviary credential remove anthropic`: the list no longer shows a stored secret and the
   Keychain item is gone (Keychain Access, search "com.iraven.aviary").

Real VM result on 2 December 2026, by the `gateway` scenario: 19 of 19 checks passed on 2 December 2026 (macOS 27.2.1), in the fifth run. Runs one to three stopped at the two faults of rulings G24 and G25; run four failed one check through a fault of the scenario's own query.

### 8.1 Waiting on the owner

1. A real Claude credential. Vault names `kv/platform/anthropic`, but it held no current
   value on 2 December 2026. Put a key there, or enter it with `aviary credential set` once
   step 2 of 8.0. Task 23 of the plan (Claude Code answers a prompt in both network modes)
   needs it and has not run.

### 8.2 Decided without the owner, to confirm

1. A blocked placeholder or foreign credential does not pause the run in v1; it is blocked
   and recorded (amendment C8).
2. `aviary credential set`, `list` and `remove` exist in v1 (amendment C9).
3. An Allow adds a rule even when its id is in `run.network.disable` (ruling G1).
4. A credential slot's host is an exact name: no wildcard and no IP address (ruling G19).
5. A rule that names a credential answers `https` only (ruling G19).
6. The real VM scenario uses real hosts that need no credential, since no shipped helper can
   use a fake upstream (ruling G22).
7. An Allow never replaces a rule: an id the run already has is refused (ruling G24).
8. A base build installs Node.js and the agent as build steps of the host, after the guest has
   the gateway's CA, not in cloud-init (ruling G25).

### 8.3 Not verified

1. The list of fields the model API checker allows was read from the public API reference on
   2 December 2026. The page did not list `temperature`, `top_p`, `top_k` or `mcp_servers`, so
   the checker refuses them. If Claude Code sends a field the list lacks, task 23 shows a 403
   that names the field; add it to the file in `apps/Aviary/Resources/rules/`, no code change.
2. The Keychain code has run against a fake only. The first real `aviary credential set` is
   the test.
3. The credential path (a secret put into a request by `av-injector`) has run in Go tests
   against a fake upstream only. On a real VM it waits for task 23.
4. The sandbox profiles in `sandbox/` were tried on macOS 27.2.1 only. On another macOS run
   `bash tests/security/sandbox-netstack.sh` and the three scripts beside it; each ends with
   "all N checks passed".
5. HTTP/2 through the proxy allows 16 streams per connection and 16 KiB of headers per
   request. If the real agent gets a 431 or a 503 that says "too many HTTP/2 requests in
   flight", note it; the limits are named constants.
6. Keychain accessibility (review C-5): the item asks for "this device only, when unlocked",
   but macOS may honour that only for a signed app with a keychain group. Check on the first
   signed build where the item lives.
7. Allow during a run (the daemon call that adds a rule to a running gateway) has run in unit
   tests with a fake gateway, not on a real VM.
8. The change of ruling G25 had no independent review; it came after the two review passes.

## 9. M4 and later

Added as each milestone is built.

### 9.1 M4 wave A (2 December 2026)

Nothing to try by hand yet: wave A is building blocks with no screen and no command. The hand
tests for Review and Apply come with wave C.

Not verified:

- No VM was booted. The guest's `flush` was tested with stand-ins for `/proc`, not on Linux.
- Apply on a volume that is not APFS (no `RENAME_SWAP`), and on a case-sensitive volume.
- Whether an ACL on a checkpoint file survives a cloned write into the project.
- A program that keeps a project file open and writes to it during an apply can lose those
  bytes; a save by name is safe (ruling H33).

### 9.2 M4 wave B (2 December 2026)

Nothing to try by hand yet: the planner, the apply executor, the diff runner and the final
checkpoint have no screen and no command. The hand tests for Review and Apply come with wave C.

Verified on a real VM, once (`make m4-integration`, scenario `run-checkpoint`): the base image
rebuilt with the protocol 2 guest, the guest answered `flush`, the checkpoint was complete, the
change set held exactly the four changes, a file the agent made in `.git` gave no row, and the
project folder was byte-identical after the run.

Not verified:

- Apply, Undo and recovery on a real VM run. They are tested on temporary folders only.
- Checkpoint timing for a large project (10,000 files, ruling H31). Measured for 10 entries:
  flush 2 ms, pause 0 ms, clone 1 ms, diff 15 ms.
- A checkpoint during a real sleep and wake of the Mac.
- A file put back by Undo or a rollback loses its extended attributes, ACL and resource fork
  (ruling H34).
- After a crash in the middle of an apply, a file named `.aviary-tmp-...` with partial content
  can stay in the project. It is listed as kept and is safe to delete by hand (ruling H34).
- One row that changed on disk since the review stops the whole apply; deselect it and apply
  again (ruling H34).

### 9.3 M4 wave C (2 December 2026): Review, Apply and Undo by hand

Use a Debug build and a root of its own, as in section 5 (`make app`, then open the app and
copy the command from Dashboard). Work in a scratch git project, not in a project you need.

| Step | Do | Expected |
|---|---|---|
| 9.3.1 | In the scratch project run `aviary run` and let the agent change one file, add one file and delete one file. End the run. | The last line reads `finished in <time> · 3 files changed · review open in Aviary`. The project folder is unchanged: `git status` shows nothing new |
| 9.3.2 | `aviary review <run-id>` (the id is on the Runs page; `aviary ps` lists only active runs) | One count line in the terminal. The Aviary app comes to the front with a Review window for that run |
| 9.3.3 | On the Runs page select the run | A chip with the number of changes. Pressing it opens the same Review window |
| 9.3.4 | In the Review window select each row | The diff of the file on the right: added lines green, removed lines red. A binary file shows a note, not text |
| 9.3.5 | Untick one row, then press Apply | Only the ticked rows arrive in the project. `git status` shows exactly them. The window shows the apply as done |
| 9.3.6 | Press Undo | The project is as before step 9.3.5. A second Undo is refused with a plain message |
| 9.3.7 | Run again. Before Apply, edit by hand a file the agent also edited. Then Apply everything | The apply stops, nothing is written, and the window names the row that stopped it. Your edit is intact |
| 9.3.8 | Run again and press Discard | The change set is gone from the Runs page. The project is unchanged |
| 9.3.9 | In Terminal: `open "aviary://review/<run-id>"` | The Review window of that run opens. A made-up id opens nothing or shows a plain message |

Verified on real VMs on 2 December 2026, each scenario once after its last fix
(`make m4-integration`): `run-checkpoint`, `run-apply-undo` (15 checks: the change set over the
daemon's API, the diff of one file, apply of all rows, the project byte-identical to the
agent's result, modes, Undo, a second Undo refused, a conflict with a hand edit that is not
overwritten) and `run-hostile-workspace`.
`run-apply-undo` passed again after the review fixes; the other two were not run again.
`make m4-gate` passed in full after the fixes.

Found by the first real run and fixed (ruling H35): a project folder that was deleted and made
again at the same path could never be applied to. The record now follows the folder at each
run start.

Changed after the one review of wave C (`docs/plans/m4-review-c.md`, ruling H36): each run now
records the identity of the project folder it started on, and Apply, Undo and resume check
against that record. If you delete the project folder and make it again between a run and its
Apply, expect a refusal that says the folder was moved or replaced. After Undo only the rows
that Undo restored are ticked again.

Known fault, open: inside the VM `chmod` on a file that came from the project fails
("Operation not permitted"), because the guest shows those files as owned by root. The agent
can still edit, replace and delete them, and `chmod` works on a file the agent made itself.
An agent that needs `chmod +x` on an existing file must copy it, change the copy and move it
back. A fix belongs to the guest's mount (user mapping) and is not planned yet.

Not verified:

- Nothing of the Review window was seen on screen by anyone. Its model has unit tests only.
- The Up and Down keys in the row list, and whether an empty window appears at launch.
- The Review window differs from the specification where the daemon's API gives no data yet:
  conflicts show only after an apply reports them, rows show no added and removed line
  counts, the diff is unified only, and the "Yours" column of a conflict is a text note.
- Apply progress is not sent to the app; a large apply shows no progress bar.
- Cancelling a running diff, and the retention sweep of old change sets (ruling H30).
- Checkpoint timing for a large project (10,000 files, ruling H31).

## 10. M6 part b, first wave (2 December 2026): the installed preview

The preview is installed on this Mac: the app in `~/Applications/Aviary.app`, the command as
the link `~/.local/bin/aviary`. It keeps its files in `~/.aviary-preview` and
`~/Library/Application Support/Aviary Preview`, never in the real folders. To install again
after a change: quit Aviary, then `make install-preview`.

### 10.1 First start

| Step | Do | Expected |
|---|---|---|
| 10.1.1 | `open ~/Applications/Aviary.app` | The main window and the menu bar icon. A window "Setup" opens by itself, because a step is not done |
| 10.1.2 | Read the Setup window | Four rows: the daemon answers (done), a base image exists (not done), a credential is stored (not done), the command is on the PATH (done, the install made the link) |
| 10.1.3 | Press the action of the image row, then build the base image on the Images page | The build runs for several minutes and needs about 3 GB. The row turns to done |
| 10.1.4 | `which aviary && aviary --version` in a new Terminal window | `~/.local/bin/aviary` and a version. If `which` finds nothing, `~/.local/bin` is not on your PATH: add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc` |

### 10.2 Claude Code with your subscription

| Step | Do | Expected |
|---|---|---|
| 10.2.1 | In Terminal: `claude setup-token` | A browser page asks you to approve. The terminal then prints a long token that starts with `sk-ant-oat`. Copy it |
| 10.2.2 | In Aviary: Settings, Credentials, "Claude subscription". Paste the token in the field and press Save | The field empties. The list shows the slot `anthropic` for `api.anthropic.com` as stored. The token itself is never shown again |
| 10.2.3 | The same by the command, in place of 10.2.2: `aviary credential set anthropic --header authorization --format "Bearer {secret}" --host api.anthropic.com` | It asks for the secret and shows nothing while you paste. `aviary credential list` names the slot |
| 10.2.4 | In a scratch git project: `aviary run` | Claude Code starts in the VM, signed in, and answers a prompt |
| 10.2.5 | In the VM's shell or in the agent: print the environment variable `CLAUDE_CODE_OAUTH_TOKEN` | A placeholder that starts with `avx_ph_`, not your token |
| 10.2.6 | Settings, Credentials, Remove on the slot | It asks once, then the slot is gone |

If 10.2.4 fails with a sign-in or network error, note the host in the message: the gateway
rule for the other endpoints Claude Code calls with a subscription (`anthropic-account`,
amendment B13) is not written yet.

### 10.3 The new screens

| Step | Do | Expected |
|---|---|---|
| 10.3.1 | Sidebar, Review | With no finished run: one sentence that no run has changes to review. After a run that changed files: one row per run with the project, the end time, the number of changes and the state |
| 10.3.2 | Press a row | The Review window of that run opens |
| 10.3.3 | Apply in the Review window, then look at the Review page | Within a few seconds the row reads Applied |
| 10.3.4 | Runs page, select a run | Tabs Timeline, Network, Info, with Info selected. Info lists the fields of the run. Timeline and Network show one sentence |
| 10.3.5 | App menu, "Setup…" | The Setup window opens. With "Do not show at launch" ticked it stays closed at the next start |
| 10.3.6 | Type a token in the Credentials field, do not save, go to another page and come back | The field is empty |

### 10.4 Open mode, for now (amendment C12, 2 December 2026)

The owner's first run failed: the gateway refused the request of Claude Code
(`field context_management (unknown field)`), and Claude Code showed that as "Please run
/login". The owner decided that for now everything passes and is recorded. The preview's
`~/.aviary-preview/config.yaml` now sets `run.profile: open-network`.

| Step | Do | Expected |
|---|---|---|
| 10.4.1 | Quit Aviary (menu bar icon, Quit), then in the repository: `make install-preview` | Ends with `install-preview: installed ...` |
| 10.4.2 | `open ~/Applications/Aviary.app`, then in a scratch project `aviary run --net open` | The first line of the run names `open network, monitored`. Claude Code answers a prompt without asking for a login |
| 10.4.3 | Without `--net open`: `aviary run` | The same first line, from the config file. If it reads `allowlist`, the daemon did not take the file: use `--net open` and report it |
| 10.4.4 | Do not use `/login` inside the VM | The token comes from the gateway. A login inside the VM would put a real token in the VM |
| 10.4.5 | `aviary credential list` | The slot `anthropic` is stored |

Known limits in open mode: a request body to `api.anthropic.com` over 32 MiB is refused, and
so is a method other than GET, HEAD, POST, PUT, PATCH, DELETE and OPTIONS on that host.
Known fault: `aviary config show` and `aviary config validate` without `--root` look in
`~/.aviary`, not in the preview's folder.

### 10.5 Not verified by anyone yet

- Open mode with a real token: built and tested on the daemon's rule plan only, reviewed once,
  not run on a VM.

- No person has seen these screens. They were built and compiled, their models tested with
  fakes, and two of them rendered to images by the Xcode tests.
- No real token was used: steps 10.2.1 to 10.2.5 are untested (M3 task 23). The subscription
  path may need the `anthropic-account` rule.
- The first start of the installed app, its background service and the base image build in the
  preview folders were not run by the managing session; the owner starts the app.
- Review finding R-6 is open: the Review page asks the daemon once per ended run, one after
  the other, so it fills slowly with a long history.

## 11. M5 wave 1 (3 December 2026): the live trace

What it is: the Timeline and Network tabs of a run now show what the host sees, while it
happens. What it is not yet: the agent's own steps (prompt, answer, tool calls). They come
with wave 2, the decoder.

Install first: quit Aviary, `make install-preview`, open the app (steps 10.4.1 and 10.4.2).
The new daemon speaks protocol 3, so an app and a daemon of different builds do not talk.

| Step | Do | Expected |
|---|---|---|
| 11.1 | Start a run (`aviary run`), open the app, Runs, select the run, tab Timeline | A row `RUN  Run started`, then DNS and NET rows as Claude Code starts |
| 11.2 | Send one prompt to Claude Code and watch the Timeline | New NET rows for `api.anthropic.com/v1/messages` appear within about a second after each request ends. A long model call shows when it is done |
| 11.3 | Scroll up while rows arrive | The list stays where you are and a pill counts the new events. At the bottom it follows the newest row |
| 11.4 | Click a row | It opens in place and shows its fields, with Copy |
| 11.5 | Type a host in the search field; switch "Errors only" on | Only matching rows remain |
| 11.6 | Tab Network | The coverage line, the chips All, Inspected, Metadata only, Blocked, and one row per request with Method, Host, Path, Status, Sent, Received, Duration, Rule |
| 11.7 | Run once with `aviary run --net allowlist` and let the agent fetch a host that is not allowed | A red BLOCKED row with the reason in both tabs |
| 11.8 | End the run and select it again | `Run completed (exit 0)` as the last row; the tabs load once and stop asking |

The trace page (wave 1b):

| Step | Do | Expected |
|---|---|---|
| 11.9 | Runs: press Open on a run (or double click it) | The page becomes the trace: runs at the left, the Timeline in the middle, the session panel at the right |
| 11.10 | Click the arrow on the open run at the left | Its details and the changes chip open under its name |
| 11.11 | Look at the session panel | "Host" shows requests, blocked, sent, received and duration, and they grow while the run works. "Agent" and the context meter say "Not reported" until wave 2 |
| 11.12 | Press the panel button at the top right; make the window narrow | The session panel hides and comes back |
| 11.13 | Press Back or Escape | The list of runs at full width |

Not verified by anyone yet:

- The trace page in a live window: Open, Back, Escape, Return, the disclosure, the hiding of
  the panel. Checked by rendered pictures only.
- The two tabs in a live window. They were checked by model tests and by rendered pictures
  only; following the newest row and the pill were checked as a rule, not on screen.
- The trace on a real VM. The scenario of plan task T6 was not run in this wave.
- The time from a request to its row.

## 12. M5 wave 2 (3 December 2026): the agent's trace, the detail window and session settings

Install again first, since the daemon's protocol number is now 4: quit Aviary, then run
`make install-preview`. Start a new run; older runs have no agent trace and no captures.

### 12.1 The runs list and the trace

1. Open Runs. Expected: no Open button; a click on a row opens the run.
2. Give the agent a small task that uses a tool. Expected: the Timeline shows a "Turn 1"
   divider, then USER, ASSISTANT and TOOL rows as they happen, and marks in the Input, Model
   and Tools lanes. The views Duration, Turns and Calls change the lanes.
3. Look at the right panel. Expected: Model, Turns, Tool calls, Tokens in, Tokens out, Cached
   tokens and the context window show numbers, not "Not reported". Cost is hidden when the
   agent does not report it.

### 12.2 The detail window

1. Click a NET row for `api.anthropic.com`. Expected: a window with tabs for the summary, the
   headers, the request and the response. The request shows ordered JSON; the response shows
   one block per stream event. The `authorization` and `x-api-key` values read `[redacted]`.
2. Click a TOOL row. Expected: the tool's name, its input and its result.
3. Use Previous and Next. Expected: the window moves through the rows and keeps the tab.
4. Open a large download. Expected: the body is cut at 1 MB with a note; a body over 256 KB
   shows as raw text with "Too large to format".

### 12.3 Session settings

1. In the right panel find "Session settings". Expected: profile, network mode with "Fixed
   for this run", file mode, change mode, the names of the credential slots and the rules.
2. In a run with the allowlist mode, type a host and press "Allow host". Expected: the host
   appears with "Added in this run", a request to it now passes, and the Timeline gets a
   system row for the change.
3. Press Remove on that rule. Expected: it leaves the list and a new request to that host is
   blocked. Start rules and rules with a lock have no Remove button.
4. Open an ended run. Expected: the same part with no controls.

### 12.4 Not verified by anyone yet

- Everything in this section on a real run. It was checked by unit tests and rendered
  pictures only. The decoder has not seen real Claude Code traffic.
- The late HTTP/2 handler fault (review finding M1) was fixed from reading the code; the
  race itself was not reproduced.
- WebSocket traffic through capture, the real 256 MiB cap of a run, and a 32 MiB request.
- An exchange already in flight when its rule is removed.
- Agent permissions and the live network mode came in wave 3: see section 13.
- `make m4-gate` was not run in this wave.

## 13. M5 wave 3 (3 December 2026): live network mode, agent permissions, Changes in the run's page

Install again first, since the daemon's protocol number is now 5: quit Aviary, then run
`make install-preview`. Start a new run.

### 13.1 The run starts at all

1. Run `aviary run --net open` in a project. Expected: the run stays up. Before the fix of
   3 December 2026 every run ended after 0s with "its network gateway stopped".

### 13.2 The list and the Changes tab

1. Open Runs. Expected: a row has no button and no menu; a click opens the run.
2. Let the agent change a file, then open the run. Expected: a third tab "Changes (n)"
   beside Timeline and Network. The Review button in the left column selects it.
3. In the tab choose a file. Expected: its diff. Apply, Later, Discard and Undo work as in
   the Review page of the sidebar, which is still there.

### 13.3 The network mode of a live run

1. In Session settings change Network from Allowlist to Open and confirm. Expected: the
   picker changes only after the daemon answers; a request to a host outside the rules now
   passes; the Timeline gets a system row for the change.
2. Start a long download from a host outside the rules, then change back to Allowlist.
   Expected: that download is cut, new requests to that host are blocked, and requests to
   allowed hosts still pass.
3. Stop the run and start it again. Expected: the mode is the one in the project file; the
   switch was for that run only.
4. Open an ended run. Expected: the network mode has no picker.

### 13.4 Agent permissions

1. In Session settings change Agent permissions from Ask to Skip. Expected: the note
   "Applies at the next start of the agent", and a system row in the Timeline.
2. Start a new run in the same project. Expected: the agent no longer asks before a tool.
   The project file now has `run.agent.skipPermissions: true`; its other lines are as before.
3. Change it back to Ask, on a live or an ended run. Expected: the next run asks again.

### 13.5 Not verified by anyone yet

- Everything in this section on a real run. It was checked by unit tests and rendered
  pictures only. The `set-mode` message was tested in the Go helpers and, from the daemon,
  against fake helpers; the two were not run together.
- A mode switch while a request is in flight.
- The panel shows the saved agent permission, not the one the live run started with.
- A project file that already had `run.agent.skipPermissions: true` now takes effect;
  before this wave it was ignored.
- The clicks themselves and the confirmation dialog; the rendered pictures cannot show the
  pickers open.
- `make m4-gate` was not run in this wave.

## 14. Wave 4: trace of a real run, lanes, the map and the agent form (3 December 2026)

Before testing: quit Aviary, then run `make geo-data` once (downloads 85 MB) and
`make install-preview`.

### 14.1 The agent's trace and the context

1. Start a run with `aviary claude-code run` in a project and give the agent a small task.
   Expected: the run starts as with `aviary run`.
2. Open the run, Timeline tab. Expected: user, tool and assistant rows, no row
   "Unrecognized model request", and "Context window" on the right shows tokens.
3. Open a row's detail window and each of its tabs. Expected: no tab stays on "Loading...".

### 14.2 The lanes

1. Expected at the top of Timeline: Duration, Turns, Calls, the lanes Input, Model, Tools
   and a time axis.
2. Drag across the lanes. Expected: only rows of that time show, with "Showing ... to ...".
   "Show all" brings all rows back. Tool rows show how long each call took.

### 14.3 Session settings

1. Agent permissions shows "Ask each time" and "Allow all" with a help line.
2. In allowlist mode, "Allow all hosts" asks for confirmation and switches to open mode.
   In open mode the first row says all hosts are allowed, and no host shows twice.

### 14.4 The map

1. Network tab. Expected: a world map with dots where the run connected; a larger dot for
   more traffic; a caption with the precision and the source.
2. Click a dot. Expected: the rows show only that place; "Show all" clears it.

### 14.5 Not verified by anyone yet

- A live run after the decoder fix. It was checked by replaying three captured calls only.
- A real drag on the lanes, clicks on the map, VoiceOver, and the pickers open.
- The map with a real run's destinations, and the app with the city table bundled.
- `aviary claude-code run` against a real daemon.
- `make m4-gate` was not run in this wave.

## 15. Wave 5: turns, zoom, one time range, live Changes, Files and Memory (3 December 2026)

Install: `make install-preview`, then start a run with two or more turns and a pause between.

1. Timeline tab. Expected: lines "Start", "Turn 1", "Turn 2" across the lanes; the view is
   "Turns" and a long pause shows as a break mark with its length. "Duration" shows the
   full axis.
2. Zoom with +, -, Option-scroll or pinch; drag to pan; "Fit". Expected: the rows below do
   not change. "Latest" returns to the present.
3. Send a prompt with nothing selected. Expected: the lanes move to the new events and the
   row list scrolls to the new row. Scroll up first: the list does not move.
4. Drag a range on the lanes, then open Network, Changes and Memory. Expected: each shows
   the range line and only what happened in it; "Show all" clears it. On the map, zoom and
   pan work; picking a place marks its events in the lanes.
5. Ask the agent to add a file and wait for the turn to end, with the run still running.
   Expected: Changes shows the file with "Changes so far, as of the end of turn N", and no
   Apply or Discard. Run `git status` in the project: nothing new from Aviary.
6. End the run. Expected: the same files, now with Apply and Discard.
7. Ask the agent to remember something. Expected: a mark on the "Memory" lane and a diff
   in the Memory tab. Each file edit shows on the "Files" lane.

Not verified by anyone: a real VM turn with a live refresh, a refresh racing the end of a
run, real drag, pinch and scroll, VoiceOver, the light appearance. The render of the live
Changes tab does not draw its file list (the renders do not draw scroll views).

## 16. Wave 6: the session page, file history, Terminal, delete and resume, run size, standby (3 December 2026)

Install: `make install-preview`. The command-line shims changed (`run`, `run -i`, Ctrl-]), so
run `aviary shims install` again. SwiftTerm is pinned at 1.11.2.

1. Run a session that edits one file and deletes another with Bash. Expected: Changes shows
   both within about 2 s of the turn's end, while the run goes on. The timeline shows Files
   (and Memory when a memory file is touched) with read and edit marks. Diffs show old and
   new line numbers and a header with the path and a kind badge, with no `\n` at line ends.
2. Click the menu bar icon. Expected: the newest session opens with the sidebar collapsed.
   A right click opens the menu. Runs opens the session page; there is no Back button.
3. Pin a session and rename it. Expected: it stays on top in every sort (date, name, path).
4. Settings: turn on "Open at login", log out and in. Expected: Aviary starts. Close all
   windows. Expected: the Dock icon goes.
5. Let the agent change a file three times. Expected: History lists three changes in order,
   each with its diff. `git status` in the project shows nothing new.
6. `aviary run --agent claude-code --prompt say hello`. Expected: it returns at once with a
   run id. The Terminal tab shows the full output on the app's own background (not black)
   and takes typing. Closing the tab does not stop the run. Stop does.
7. `aviary attach <id>`, then Ctrl-]. Expected: the shell comes back clean (cursor shown,
   no stray characters) and the run goes on. Ctrl-C goes to the agent. `aviary run -i`
   behaves the same.
8. Toolbar. Expected: the left sidebar button is at the left and the right panel button at
   the right edge; both panels open and close the same way and have the same width.
9. Switch between the tabs of a session in a small window. Expected: nothing leaves the
   window; the Timeline filters scroll sideways; the Changes file list shrinks.
10. Delete an ended session. Expected: it is gone from the list and its run folder is gone.
    Play on an ended session starts a new one that remembers the conversation.
11. Runs list and Info. Expected: each ended session shows its disk use (MB where `du -sh`
    of its folder shows GB); Info explains that Finder counts shared files in full. The
    delete confirm says "Deleting frees at least X".
12. Apply a session's changes. Expected: its `workspace` folder is gone soon after; diffs
    and History still open; Info says "Cleaned up". Undo, then apply again: it works.
    Discard another session: it is cleaned up too.
13. Leave a session with undecided changes and restart Aviary. Expected: it stays whole.
14. Leave a session idle for over a minute. Expected: it shows "Standby"; typing wakes it
    and the input arrives. Pause does the same at once. In the list the row says "Paused";
    the Terminal tab says "Standby" and "Type to wake it."
15. Ask the agent for a long task and press Pause while it works. Expected: "The agent is
    working. Pause when its turn ends." The run does not go to standby while the agent
    works, even past a minute.
    Interrupt the agent (Esc) and wait five minutes. Expected: Pause works then. The run
    does not go to standby by itself until a later turn of the agent has ended.
16. Start runs until memory runs short. Expected: the waiting run names the runs that have
    no terminal open and suggests `aviary stop <id>`.
17. Start a new session and stay on its Terminal tab. Expected: the agent's screen shows
    as soon as the run is Running, without leaving the tab and coming back.
18. Click the tabs (Terminal, Timeline, Network, Changes, Memory) anywhere on a tab: on the
    icon, between the icon and the word, near the edge. Expected: each click changes the
    tab at once.
19. Look at the window's top. Expected: no dark bar; the page starts at the top edge. The
    two panel buttons are bare icons in a thin row at the bottom of the page, the sidebar's
    at the left and the right panel's at the right. Hide the sidebar. Expected: the page
    moves below the red, yellow and green buttons and nothing lies under them. Drag the
    window by its top edge. Expected: it moves.

Not verified by anyone: real login items, real VM pause and resume, the real agent's resume
flags, private sizes on another Mac, clean-up of a large real project, Ctrl-] in terminals
other than Terminal and iTerm2's defaults, VoiceOver. Steps 17 to 19 were not run in the
real app: the window without a toolbar, clicks on controls near the window's top edge and
the attach of a run that was starting were checked only by build and unit tests.

## 17. Wave 7: tokens, background tasks, model and effort, redrawn pages (4 December 2026)

Install the preview (`make install-preview`), open a project and start a run with Claude Code.

1. Open the run and show the right panel. Expected: a Tokens group above the context meter
   with Input, Output, Cache read, Cache write and Total. Let the agent use a subagent or a
   second model. Expected: the sums grow, and one line per model appears under Total.
2. Ask the agent to run a long command in the background, for example a Python file it wrote
   first. Expected: a Background tasks group lists the command with its state and time. With
   no such command it says "No background tasks."
3. Click the task. Expected: a window with the whole command, the log with a time for each
   part, and the files the command names. Click the Python file. Expected: its content, and
   a way back. A file the agent did not write in this run says "Content not recorded."
4. In the panel's settings choose a Model and an Effort. Expected: the caption "From the next
   start"; the running agent does not change. Pause and Resume the run (or start a new one
   in the same project). Expected: the agent runs with the chosen model and effort. Choose
   Default for both. Expected: the two keys leave the project file.
5. Open Dashboard, Images, Settings and Review, in dark and in light, and make the window
   narrow. Expected: a title row, cards, nothing clipped. On the Dashboard, click a recent
   run. Expected: the run opens.

6. Look at the top of the main window. Expected: the close, minimise and zoom buttons at the
   top left; the sidebar's toggle and the right panel's toggle in one row at the top, none at
   the bottom; the first line of the right panel (Tokens) whole, not cut. Hide the sidebar.
   Expected: its toggle stands to the right of the three window buttons, not under them.
7. On Runs, select a run in the list. Expected: its details (Run ID, Agent, Project and the
   rest) are closed; the arrow on the row opens them; selecting another run closes them again.
8. In the right panel the settings row reads "Permissions" on one line.

Not seen by anyone: steps 6 to 8 in a real window (the managing session could not take a
picture of the screen). The height of the top row against the window's buttons is a guess
from the system's usual sizes.

Not verified by anyone: all of this section in the real app and with a real agent. The
background task reading (the tool's name, the text "running in background with ID", the
status of a later output read) follows what is known of Claude Code and was not checked
against a real trace. Known limits: a `--model` or `--effort` in the person's own
`run.agent.args` wins over the picker without a warning; an older image whose Claude Code
has no `--effort` fails at start when an effort is set; model names with `@`, `:` or `/`
are refused; the file content is shown only when the agent wrote or edited the file before
the task started; the Dashboard has no "waiting for you" state.

## 18. Wave 8: Runs page panels, models, terminal, full-width pages, context split, clear data (4 December 2026)

Install the preview (`make install-preview`) and open the app.

1. Open Dashboard, Images, Settings and Review. Expected: no right panel and no toggle for
   it. Open Runs. Expected: the top row holds the sidebar's toggle, a toggle for the run
   list, and at the right end the toggle for the right panel. The right panel starts at the
   same height as the run list, below the top row.
2. On Runs, hide the run list with its toggle. Expected: the open run stays open and gets
   the space. Show it again. Quit and open the app. Expected: both choices are kept.
3. In the right panel open the Model picker. Expected: Default, Fable, Opus, Sonnet, Haiku,
   the full names of the current models, and "Other" last. Choose Other and type a model
   name. Expected: a name the pattern allows is saved and shows as itself; a name with a
   space or `/` is refused with a reason. Resume the run. Expected: the agent runs with it.
4. Open the Terminal tab. Expected: the window behind shows through a little more than
   before, and the text is still easy to read in dark and in light.
5. Make the window wide and open Dashboard, Images and Settings. Expected: each page uses the
   whole width. The Dashboard shows six tiles, the recent runs as a table (project, agent,
   state, started, duration, size, changes), and cards for changes to review, the base
   image, the background service and the start command.
6. Start a run and let the agent work for some turns. Expected: under the context meter a
   coloured bar and rows (System prompt, Agent tools, MCP tools, Reminders, Your text, Agent
   text, Tool calls, Tool results, Images and other, Latest answer, Free space) with tokens
   and percent, with no sentence under them. A run recorded before
   this build shows the meter alone.
7. Open Settings, card Data. Expected: the number of ended runs and their size. Click
   "Delete all ended runs". Expected: a window that says what goes and that it cannot be
   undone, with Cancel as the default. Confirm. Expected: the ended runs leave the list;
   active runs, images, keys and `config.yaml` stay.

Not verified by anyone: all of this section in the real app. The managing session saw only
the rendered images of the pages, not a real window. Known limits:

- The context split is an estimate: the parts are measured in bytes and shown as shares of
  the tokens the provider reports. It is not the agent's own `/context` view; Skills and
  Memory files are not rows of their own (they arrive inside the system prompt and the
  reminders).
- Why Claude Code in the VM offers fewer models than the owner's own Claude Code was not
  found out. The list is Claude Code's own; Aviary does not filter it. "Other" and `/model`
  in the terminal take any name the account allows.
- "Delete all ended runs" deletes runs only. It does not delete images, credentials or the
  configuration. If the owner meant those too, that is a further step and needs his word.
- The Dashboard's recent runs carry no token total and no model: the run list does not
  carry them.

## 19. Wave 9: files into a run by drop and paste, the model list from Claude Code (4 December 2026)

Install the preview first: `make install-preview`. The daemon and the app must both be the
new build (protocol 13).

1. Open a run that is Running, tab Terminal. Drag a file from Finder (one from outside the
   project, for example from Desktop) onto the page. Expected: a highlight while the file is
   over the page, a line "Copying 1 files..." for a moment, then a path
   `/mnt/share/inbox/1-<name>` appears at the agent's prompt, not yet sent. Press Return
   and ask the agent to read the file. Expected: it can.
2. Drop the same way while another tab (Timeline) is open. Expected: the page switches to
   Terminal and the path is typed.
3. Drop a file that lies inside the run's working folder. Expected: its own Mac path is
   typed and nothing is copied.
4. Copy a file in Finder (Command-C) and paste in the Terminal tab. Expected: as step 1.
   Copy a part of the screen to the clipboard (Control-Shift-Command-4) and paste. Expected:
   `/mnt/share/inbox/<n>-pasted-image.png`. Copy text and paste. Expected: the text, as
   before.
5. Drop a folder, and drop 21 files. Expected: one line that says why it was refused; nothing
   typed. Drop on a run that has ended. Expected: "The run is not running."
6. In Terminal or iTerm: `aviary attach <run>`, then drag a file from Finder into the
   window. Expected: the guest path `/mnt/share/inbox/<n>-<name>` is typed in place of the
   Mac path. Drag a file from a hidden folder (for example from `~/.ssh`) or from
   `~/Library`. Expected: the Mac path stays as it is and nothing is copied. With
   `aviary attach --no-paste-files <run>` no path is ever replaced.
7. End the run and delete it. Expected: its inbox is gone with the VM's folder.
8. Open the panel's settings of a project that uses Claude Code. Expected: the Model picker
   holds the models of the Claude Code on this Mac (on 4 December 2026: 16 entries, with
   the Mythos models), "Other" last, and under the panel the line "Model list: From Claude
   Code on this Mac". "Refresh" reads it again. With no `claude` in `~/.local/bin`,
   `/opt/homebrew/bin` or `/usr/local/bin` the line says "Built-in list" and the tooltip
   says why.
9. Choose a Mythos model in the picker, start a run and send a prompt. Expected: not known,
   see below.

Not verified by anyone: all of this section in the real app, with a real VM, a real drag, a
real pasteboard and a real terminal program. The managing session ran the tests and saw
rendered images only. Known limits and open points:

- Why the VM's own `/model` list is short: Claude Code builds the long list from the
  account (a catalogue it keeps per account in `~/.claude/cache/model-catalog/`). The VM
  logs in with the token of `claude setup-token`, which carries no account, so Claude Code
  there shows its five built-in entries. Shown on the Mac with an empty configuration
  folder and only that kind of token: five entries. Not found out: whether the provider
  lets that token use each model the picker now lists (step 9). If a model is refused, the
  run's terminal says so; the cure would be a login in the VM that carries the account,
  which is a further step and needs the owner's word.
- The model list is read by starting the person's own `claude` once per start of the app
  (no model call, at most 20 seconds). It was never run against the real program by the
  tests. A helper that `claude` starts and that leaves its process group cannot be ended.
- In a terminal the CLI cannot tell a dropped file from pasted text: a pasted text that is
  only the path of an existing, readable, not hidden file outside `~/Library` copies that
  file into the VM at paste time, before Return. `--no-paste-files` or
  `AVIARY_NO_PASTE_FILES=1` turns this off. Nothing in the raw terminal says that a file
  was copied.
- "Inside the project" is judged by the run's working folder, because the run's record
  carries no project root. A project file outside the working folder is copied.
- A copy the daemon has begun is not stopped when the hand-over is cancelled in the CLI;
  the file stays in the inbox until the run ends.
- No test covers: a run on standby, the daemon stopping during a copy, "no free name left"
  in the inbox, the run id of the live XPC call in the CLI.
- The independent reviews (`.build/w9-review-1.md`, `.build/w9-review-2.md`, not committed)
  covered the code before the fixes. The managing session read the main fixes itself; they
  had no second independent review.

## 20. Wave 10: shell terminals in the run's VM (4 December 2026)

Install the preview first (`make install-preview`). The guest program changed, so the base
image and each project image are built again at the next start of a run (some minutes, once).
A run that was started before the install keeps its old image: its shell button answers "This
run's image is older than shell terminals. Start the run again to rebuild it."

1. Start a run and open its Terminal tab. Expected: a fourth button after Pause, with the
   help text "Shell terminals". For a run that is not Running the button is off.
2. Click it. Expected: a part opens below the agent's terminal with one tab, `bash 1`, and
   a prompt of the VM's user in the run's working folder. Type `whoami`, `pwd` and `ls`.
3. Click "+". Expected: `bash 2`. Open eight tabs; a ninth shows the sentence "At most 8
   shells can be open at once. Close one and try again." in its tab.
4. Double click a tab, type a name, press Return. Expected: the new name. Escape, or a click
   elsewhere, keeps the old name. "Rename" in the tab's context menu does the same.
5. Close `bash 2` with its mark and click "+". Expected: the new tab is `bash 2` again (the
   smallest free number).
6. Drag the line between the two terminals. Expected: it moves between a fifth and four
   fifths of the height. Resize the window; both terminals follow.
7. In a shell run `cat` on a large file, or `yes | head -n 2000000`. Expected: the output
   runs to the end and the shell stays open.
8. In a shell type `exit`. Expected: the tab stays and shows "Shell ended." until closed.
9. Hide the part with the button and show it again; open another run and come back.
   Expected: the tabs, their names and their content are still there.
10. In a shell install something small (for example `pip install --user cowsay`). Expected:
    it works or is refused under the same network rules as the agent; the Network tab shows
    the requests.
11. Leave a shell open and wait longer than the standby time. Expected: the run does not go
    to standby by itself. Pause by hand still works; a key in a shell wakes the run.
12. Stop the run. Expected: all its tabs go, and the button is off.
13. Look at the run's recording and Timeline. Expected: nothing typed or shown in a shell is
    there.

Not verified by anyone: all of this section in the real app with a real VM. The managing
session ran the tests and saw rendered images only. Known limits and open points:

- Nothing of the guest's shell code ran on Linux. The Go tests ran on the Mac with a fake
  process starter; the tests that need a real pty, the session kill through a pidfd and the
  file descriptor check were compiled for Linux only. Step 2 is the first real run.
- The session kill of the guest (`guest/linux/internal/run/session.go`) changed for the
  shells; the end of the agent's own run uses the same code. Watch that Stop still ends a
  run cleanly.
- A shell is not private from the agent: same user, same VM. The agent can see and signal
  the shell's processes. Do not type a secret into a shell.
- The first plan put the shell on vsock port 1024, which an unprivileged guest process can
  bind. It is 1019 now (amendment A1). The A1 probe covers it; the probe was not run in a VM.
- The app tells the guest's refusal sentence from shell output by its form (one short plain
  sentence, then the close), because the link joins the two kinds of output.
- Shell terminals are not in the CLI, take no file drop and do not survive a restart of the
  app (ruling J4). After a restart of the app the shells of a run are gone.
- The independent review (`.build/w10-review-1.md`, not committed) covered the code before
  the fixes: 0 High, 3 Medium, 9 Low. The fixes had no second independent review; the
  managing session read the session kill change and the amendment only.

## 21. Wave 11: model list, base image by itself, shell toggle at the bottom (4 December 2026)

Plan: `docs/plans/m5-wave11-plan.md`. Install the preview first (`make install-preview`).
Nothing of this wave ran in the real app, against the real `claude`, or in a VM.

Model list (K1):

1. Open a run and look at the Model picker in the right panel. Expected: the models of the
   newest Claude Code on this Mac (16 with version 2.1.326, among them
   `claude-mythos-5-2`), each with Claude Code's own name and its value. The caption names
   the version, for example "From Claude Code 2.1.326 on this Mac".
2. Choose `claude-mythos-5-2`, stop the run and start it again. Send one prompt. Expected:
   either the answer comes from that model (the panel's Tokens section names it), or Claude
   Code says the model is not available for this sign-in. Please report which. This is the
   open question of roadmap ruling R4: the VM signs in with the `claude setup-token` token,
   and it is not known whether that token may use the account's further models.
3. In the VM's terminal type `/model`. Expected for now: Claude Code's built-in rows only
   (five). This is not a fault of the proxy; a sign-in that carries the account is planned
   for wave 14.

Base image (K2):

4. Open Images. Expected: the base image card says "Up to date", "Out of date", "Not
   built" or "Building".
5. After this install the base is out of date (the guest program changed in wave 10 or the
   image is older). Expected: a build starts by itself, the card says "Building by itself:
   the base image is out of date." and the log lines appear. It takes minutes.
6. Start a run while no current base exists. Expected: the run waits for the base build and
   then starts; it does not stop with a message to build the image first.
7. With a run active, press "Rebuild Base Image". Expected: the build starts, or the page
   says in plain words that memory or disk is not enough. The text "A run is active. Stop
   it before building." is gone. The active run goes on with its image.
8. After the build, look at the disk use on Images. Expected: the old base is removed once
   no run uses it (at the latest after the background service starts again).

Shell toggle (K3):

9. Open a Running run, Terminal tab. Expected: a thin bar at the bottom with one toggle at
   its right end, in the look of the side bar toggles. The old button after Pause is gone.
10. Click it. Expected: the shell part opens with `bash 1`, as before. Click again: it
    hides, the shells stay. On a run that is not Running the toggle is off.

Handed streams (K4):

11. In a run's VM, open many connections at once, for example
    `for i in $(seq 1 40); do curl -sS -o /dev/null -w '%{http_code}\n' https://api.anthropic.com/ & done; wait`.
    Expected: every line is an HTTP status, none is a connection error. Before this wave a
    few in a hundred streams could arrive dead (the test of that part failed 19 of 300
    times; after the change 0 of 1000).

Not verified, and open points:

- The change to the handed streams (K4) was tested in Go only, never between the real
  av-netstack and av-proxy of a run.

- The app does not read `images.autoRebuild`: it builds an out-of-date base by itself in
  every case. The daemon respects the key at a run start. Planned with the settings of
  wave 12.
- The Cancel button of a base build is gone: the daemon has no cancel call for it.
- The case of a build beside a running VM was tested with fakes and the real memory budget
  type only, never with two real VMs.
- The 404 of `GET /api/claude_code/settings` is Anthropic's answer for "no managed
  settings" and is harmless; the gateway passed the request unchanged.

## 22. Wave 12: Settings tab, CLI flags and reference, further folders, changed-copy notice, and the faults of the real run (4 December 2026)

Install the new preview first. The base image is built again by itself at the first run
(the guest binary changed); wait for it.

Faults of the real run of 4 December:

1. Copy. In the agent's terminal select text with the mouse as Claude Code offers it.
   Expected: the note "The agent copied N characters" shows under the terminal and Cmd+V in
   another app pastes that text. Then hold Option and drag: a selection of the Mac's own
   shows; Cmd+C or right-click, Copy, copies it.
2. Scroll. Turn the wheel in the agent's terminal while Claude Code shows a long answer.
   Expected: the view moves. In a shell terminal run `seq 1 500` and scroll back.
3. Drop. Drag a picture file from Finder onto the agent's terminal; then a picture out of
   Preview or a browser; then a screenshot thumbnail. Expected each time: a path under the
   run's inbox is typed at the agent's prompt, and the agent can read the file.
4. Map. Open the Network tab in light and in dark mode. Expected: the land's outline and
   the dots are plain to see.
5. Lists. Open Timeline and Network of a live run. Expected: the newest row is on top, the
   times stand in a rail at the left and never go backwards on the way down. Scroll down
   and wait: the rows you read do not move, and a pill with an up arrow counts the new
   rows; at the top, new rows appear on top.

Settings tab and further folders:

6. Open the run's Settings tab (after Memory). Expected: groups Agent, Virtual machine,
   Network, Folders, Image; each row shows its value and where it came from.
7. Change CPUs, then stop and start the run. Expected: the row says Project and the VM has
   that many CPUs (`nproc` in a shell terminal).
8. Folders, "Add folder…": choose a folder outside the project. Start a new run. Expected:
   in a shell terminal the folder is at exactly the Mac's path, its files are there, and
   `touch <that path>/x` fails (read-only). `touch /mnt/share/volumes/0/x` fails too.
9. Add `~/.ssh` or a folder inside the project. Expected: a refusal in plain words that
   names the folder; nothing is saved.
10. With a run active, edit a file of the project on the Mac. Expected within a few
    seconds: "The Mac's copy changed after this run started: 1 files" with the path. Undo
    the edit: the notice goes.

CLI:

11. `aviary run --help`. Expected: every option with a long name, the short forms
    `-a -P -n -A -V -c -m -v -M -e -i`, values and defaults.
12. `aviary reference` and `aviary reference run`. Expected: the whole reference, the same
    text as `docs/cli-reference.md`.
13. `aviary run -c 4 -m 8G -v ~/Documents/some-folder -M <model> -e high`. Expected: the
    run starts with those values; the Settings tab shows them as "This run".
14. `aviary settings <run>`, `aviary settings set <run> run.vm.cpus 6`,
    `aviary settings unset <run> run.vm.cpus`.

Not verified, and open points:

- Nothing of this wave ran in the real app or a real VM: the guest's mounts (read-only
  binds, `nosuid`, `nodev`) were tested with fakes only, never on a Linux kernel.
- The terminal's mouse, drag and menu handling was built without a window; steps 1 to 3
  are its first real test. Why the drop of 4 December did nothing was not proven; both
  likely causes are covered.
- Claude Code may copy on a key press in some mode; the clipboard rule (C40) accepts only
  a copy right after a mouse release. If "copied" shows and nothing arrives, say which
  keys were used.
- Live scrolling of the reversed lists has no automatic test (step 5).
- The import log line goes to the system log (category `api`), not to `aviaryd.log`.
- Changes on the Mac made before the watch starts are not seen (C39).
- A further folder is read-only; writing back is not built.
- The help text of `--allow` does not say whether it adds to the configured hosts or
  replaces them.
- The folder picker's window was never opened by a test. The CPU and memory steppers have
  their own Save button; their bounds (1 to the Mac's cores, 1 GB to the Mac's memory) are
  the builder's choice. The render pictures draw the steppers as a placeholder.
- With `images.autoRebuild` off, the Images page says "Automatic rebuild is off
  (images.autoRebuild)." and starts no base build by itself; not tried in the real app.

## 23. Wave 13: ports, firewall, bypass hosts (5 December 2026)

Install the new preview first. The base image is built again by itself at the first run
(the guest binary changed); wait for it.

Ports:

1. In a run's Settings tab, group Ports, add guest port 8000 with an empty Mac port. Stop
   and start the run. In a shell terminal of the run: `python3 -m http.server 8000`.
   On the Mac: `curl http://127.0.0.1:8000/` and `curl http://[::1]:8000/`. Expected: the
   row says Listening and both answer.
2. From another machine on the network: `curl http://<the Mac's address>:8000/`. Expected:
   no connection (the Mac listens on loopback only).
3. On the Mac run `nc -l 9000`, then add `9000:8000` and start a run. Expected: the run
   starts, and the row says In use with the reason.
4. Add Mac port 80. Expected: a refusal in plain words; nothing is saved.
5. Put the run on standby, then wake it. Expected: the row says Closed, then Listening,
   and `curl` works again. After the run ends `lsof -iTCP:8000 -sTCP:LISTEN` shows nothing.
6. CLI: `aviary run -p 8000 -p 9000:8000 ...`.

Firewall:

7. Open the group Firewall. Expected: blocked countries shows North Korea (KP), from
   Default, and the credit of the country data stands in the group.
8. Add a blocked domain (for example `example.com`), start a run, `curl https://example.com`
   in the VM. Expected: refused, and the Network tab shows the row as blocked.
9. Add a blocked address: the address of a site you can name (`dig +short example.org` on
   the Mac). In the VM `curl https://example.org`. Expected: refused, and the row says
   "Blocked by address rule".
10. Add a country you can test against (for example the country of a site you know is
    hosted there). Expected: the row says "Blocked by country rule: <name> (<code>)".
11. Remove North Korea. Expected: the list is empty, the row says Project, and it stays
    empty after a restart of the app.
12. Type a wrong address (`10.0.0.300`, `fe80::1%en0`). Expected: a refusal in the row.
13. CLI: `-D <domain>`, `-b <address or range>`, `-C <code>`.

Bypass hosts:

14. Add a bypass host that pins its certificate or that you want to leave unread. Start a
    run and call it from the VM. Expected: it works, the Network tab shows one row
    "Bypassed, not inspected", counted under metadata only, with no path and no body.
15. Put the same host on blocked domains. Expected: blocked; the block wins.
16. Add a bypass host for which the project has a rule with a credential or a path limit.
    Expected: the run does not start, and the message names the host and the reason.
17. Add `*.com`. Expected: refused.
18. CLI: `-B <host>`.

Not verified, and open points:

- Nothing of this wave ran in the real app or a real VM. The guest's port relay, the
  half-close through the VM's socket and through av-netstack, throughput, and the `::1`
  listener on this Mac were tested with fakes or loopback only.
- A change to ports, firewall or bypass holds from the next start or Resume, not live.
- Nothing of a forwarded connection is recorded, and every process on the Mac can reach a
  forwarded port.
- A domain rule does not stop a request to the address itself. The country of an address
  is that of the edge that answered (a CDN answers from near the Mac), from a monthly
  table.
- On a network where the Mac makes NAT64 addresses itself without a DNS64 answer for
  `ipv4only.arpa` (for example a prefix from router adverts, PREF64), a name with only an
  IPv6 answer that leads to a blocked country is not caught unless an IPv4 answer of the
  same name is blocked; after a change of network the old prefix is kept for up to one
  minute; no real DNS64 network was tested, only fake resolvers.
- Clients that send a GREASE ECH extension in their TLS hello (Chrome, Electron) are
  refused by the hello reader, on the bypass path as on the normal one. Not new.
- A bypass entry is a raw tunnel to every name it matches; a wide pattern such as
  `*.amazonaws.com` is accepted.
- The CLI prints no line for a port's state; `aviary settings <run>` shows the list only.
- The run lifecycle tests of the ports were not mutation-checked.
- The Settings tab's text fields and the country picker were never drawn by a test (the
  render pictures show a placeholder), and VoiceOver was not tried.
- The descriptors of the port listeners are not close-on-exec from their creation (Darwin
  has no call for it); a child the daemon starts in that moment could inherit one.
- In a rare case (the injector's verdict does not arrive within 45 seconds, or cannot be
  written) one bypassed connection gives two rows in the Network tab.
- The fixes that followed the third review were checked by tests and mutation checks and
  read by the managing session, not by a further independent review.

## 24. Context plan, stage 1: the Context tab, sizes, suggestions, the record (5 December 2026)

Install the new preview first. The daemon moves its database to schema 7 at the first
start. Nothing in this section was run in the real app or with a real VM.

The size:

1. In a run's Settings tab, group Context, set the size to a value inside the shown range.
   Stop and start the run. Expected: the run's first event and the Context tab show that
   size, and Claude Code in the VM compacts near it.
2. `aviary run --context-size <n> ...`. Expected: the same. A value outside the range is
   refused in plain words before the VM starts.
3. `aviary settings set <run> context.warnAt 60` and `context.actAt 85`. Expected: saved;
   `actAt` below `warnAt` is refused.

The Context tab:

4. Start a run and give the agent a task that reads many files. Expected: "Now" shows the
   tokens of the newest request against the size, "Over time" draws one point per request,
   "Parts" splits the request (system, tool definitions, MCP, messages, tool results), and
   "MCP servers" lists each server by name with its count and bytes.
5. Let the agent pass the warn mark. Expected: a notice in the tab, and with
   `auto.context` at `suggest` a row under Suggestions.
6. While the agent works, look at Compact now, Clear and the Apply of a "compact"
   suggestion. Expected: all three are off, with the reason. When the turn has ended they
   are on.
7. Press Compact now after the turn. Expected: `/compact` appears in the agent's terminal
   and runs; the tab shows a compaction.
8. Press Clear. Expected: a question first; after Yes `/clear` is typed.
9. Press Apply on a suggestion that sets the size. Expected: the Settings value changes,
   the row says "Applied.", and the Timeline has an Advisor row. Press Dismiss on another:
   the row goes and the Timeline has a row.
10. Press Export. Expected: a file with one JSON line per suggestion (ids and numbers, no
    text of the task), mode 0600.

The CLI:

11. `aviary context <run>`. Expected: the numbers of the tab, and the suggestions when the
    level is `suggest`. `--json` holds the keys `adviceLevel` and `suggestions`.
12. `aviary context <run> export -o advice.jsonl`. Expected: a new file, mode 0600. A
    second call with the same path is refused. An unknown run says "No such run.".

Settings that must be refused for now:

13. `aviary settings set <run> auto.context apply` and `auto.provider local-model`.
    Expected: each refused in plain words; nothing is saved. (`context.atAct compact` and
    `pause` are accepted since stage 2, section 25.)

Not verified, and known limits:

- Whether the header `x-claude-code-request-class` reaches the gateway from the real
  Claude Code, and so whether the class of a request is ever other than "main".
- `--autocompact` with the real Claude Code in the VM at a size the person set.
- Compact and Clear typed into a real terminal; the daemon taking the app's and the CLI's
  "shown" reports end to end.
- A side request after the end of a turn keeps Compact and Clear off until the next turn
  (the check fails closed, see `docs/plans/context-plan.md`, "Stage 1 state").
- A small request that drops under half of the one before can hide the warn mark until a
  larger request comes.
- Not built: `aviary context <run> compact`, a Compact button in the side bar, Compact
  and Clear for an agent definition the person wrote, suggestions at the `apply` level.
- The Advisor lane of the trace was not drawn by a render test.
- The gateway test `TestRefusedHandoffsAreLoggedWithALimit` failed once in the gate under
  load ("a TCP connection was made") and passed alone. Its list of refusals was as long as
  its count of dials; the list is longer now. The cause (the guest sends a SYN again under
  load) is a reading of the test, not a proven fact.
- The fixes that followed the reviews were checked by tests and read by the managing
  session, not by a further independent review.

## 25. Context plan, stage 2: the MCP allowlist, compact or pause at the act mark (5 December 2026)

Install the new preview first. The XPC protocol is 20, so the app, the CLI and the daemon
must all be the new ones. Nothing in this section was run in the real app or with a real
VM. Use a project that has a `.mcp.json` with at least two servers.

The MCP allowlist:

1. In a run's Settings tab, group Agent, look at "MCP servers". Expected: "All servers of
   the project" while nothing is set.
2. Add the name of one server and start the run. In the agent type `/mcp`. Expected: only
   that server is listed, and no approval question was asked at the start.
3. Set the list to "No MCP server" and start the run. Expected: `/mcp` lists none.
4. `aviary run --mcp-allow <name> ...` and `aviary run --mcp-allow none ...`. Expected:
   the same as steps 2 and 3, for that run only.
5. Add a name the project does not define. Expected: the run starts, with a note that the
   name is unknown.
6. Type a name with a space or a dot, or `--mcp-allow 'a b'`. Expected: refused in plain
   words; nothing is saved and no VM starts.
7. With a list set, start a run whose own agent arguments hold `--mcp-config`. Expected:
   the start is refused.
8. In the Context tab look at the fixed overhead and "MCP servers" with and without the
   list. Expected: fewer servers, a smaller fixed part.

At the act mark:

9. `aviary settings set <run> context.atAct compact`, and a low `context.actAt` (60) with
   a small `context.size` so the mark comes soon. Give the agent a long task and do not
   type. Expected: when a turn ends past the mark, `/compact` appears in the terminal and
   runs once; the Timeline has an Advisor row "Aviary acted at the act mark"; the Context
   tab shows a compaction.
10. The same, but type a few letters without Enter while the agent works. Expected:
    nothing is typed by Aviary, your letters are untouched, and the Timeline has one
    Advisor row that says Aviary did not act. Press Enter or erase and send a line: at the
    next turn end past the mark it acts.
11. `context.atAct pause`. Expected: at the mark the run goes to standby with "paused when
    the context passed the act mark"; the first key wakes it.
12. `aviary context <run> compact` after a turn has ended. Expected: one line that the
    daemon typed the command, and it runs. While the agent works: refused with the reason,
    exit code 70. `aviary context <run> clear` likewise.
13. Compact now and Clear in the Context tab. Expected: as in section 24, steps 6 to 8;
    they now go through the daemon. A refusal shows the daemon's reason.

Not verified, and known limits:

- Guessed facts G1 to G7 of `docs/plans/context-plan.md` ("Stage 2 plan"): strict mode
  loads only the generated file; the file's form; no approval prompt under strict mode; the
  file is read at start only; `/compact` and Enter in one frame run a compaction; what
  typing into half-typed text does; the compaction shows in the trace and resets the mark.
- `--mcp-config={file}` as one argument was chosen by the review from the agent's help
  text, not shown by a real run. Step 2 shows it.
- The daemon acts only when the main agent's requests carry the class `main`. Whether the
  header reaches the gateway from the real Claude Code is not known (section 24). If it
  does not, steps 9, 11 and 12 never act; say so and the check is changed.
- Input counts as sent only when it ends with Enter. A terminal that sends other bytes by
  itself (a focus report, a mouse report) after the last Enter holds the daemon back until
  the next line is sent. Step 9 with the app's terminal open shows whether this happens.
- The agent can change the allowlist file in its own home; it is read at start only. The
  layer the agent cannot write comes with stage 3.
- In a run of more than 200,000 events the daemon does not act at the mark.
- The standby event of a pause at the mark has no label of its own in the trace page; the
  Timeline shows the event's text.
- The fixes that followed the review were checked by tests and read in part by the
  managing session (the typing gate of the clock), not by a second independent review.

## 26. Wave 14: sign-in per agent (5 December 2026)

Install the new preview first. The XPC protocol is 21, so the app, the CLI and the daemon
must all be the new ones. Nothing in this section was run in the real app, with a real VM
or with a real credential. The command `claude setup-token` was never run by Aviary; three
facts about it are guesses (G1 to G3 below) and only your run can check them.

Your stored credential: the slot `anthropic` is not moved or deleted. It counts for the way
whose header it has until you store that way again.

The ways, in the app:

1. Open Settings, Credentials. Expected: two rows, "API key" and the subscription way, each
   with its state. The way your old slot holds says it is stored in the old slot
   `anthropic`, and it carries the mark of the way a run takes.
2. Open the subscription way and press the Run button. Expected: a terminal under the row
   runs `claude setup-token`; you follow its steps in the browser.
3. G1 and G2: when the command prints the token, Expected: the line under the terminal says
   a token was found, with its length, and offers Store and Cancel. If it says no token was
   read, paste the token in the field beside it and tell the managing session what the
   command printed around the token (not the token).
4. Press Store. Expected: the way's state is "stored"; `aviary credential list` shows the
   slot `anthropic-subscription`; the token appears in no log and not on the pasteboard.
5. Open the API key way, paste a key, Save. Expected: both ways are stored together.
6. Remove one way. Expected: a confirmation; only that way's slot goes.
7. A fresh install (or after removing every way): the setup window's credential step shows
   the same rows and is done once one way is stored.

The way of a run:

8. With both ways stored and nothing set, start a run. Expected: it takes the first way of
   the definition (the API key). In the VM `env | grep -E 'ANTHROPIC_API_KEY|CLAUDE_CODE_OAUTH'`
   shows one variable only, with a value that starts with `avx_ph_`.
9. In a run's Settings tab, group Agent, set "Sign-in" to the subscription way and start
   the run. Expected: the VM has only `CLAUDE_CODE_OAUTH_TOKEN`, and the agent answers.
10. G3: at the first start with a changed way, Expected: Claude Code asks nothing new about
    the login.
11. `aviary run --sign-in api-key ...`. Expected: that run takes the API key; the setting
    is not changed.
12. `aviary run --sign-in nothing ...`. Expected: refused, with the list of the ways.
13. Remove the subscription way and start a run that names it. Expected: refused; the text
    names `aviary sign-in --way subscription`.
14. Set `run.agent.signIn` at the global level (`aviary settings`) and start a run in
    another project. Expected: it takes that way.

The CLI:

15. `aviary sign-in`. Expected: a table of the ways with their state and a mark on the
    default, then the question which way.
16. Choose the subscription way. Expected: `claude setup-token` runs in your terminal; after
    it ends Aviary asks for the token with no echo; you paste it; it is stored.
17. `aviary sign-in --json`. Expected: the ways as JSON, no secret, no question.
18. `aviary sign-in --way api-key < keyfile`. Expected: stored from stdin, nothing echoed.

Not verified:

- Everything above in the real app and a real VM; the build and the unit tests only.
- G1: `claude setup-token` prints the token in plain text with the prefix `sk-ant-oat01-`.
  If the command wraps the token over two lines the app does not read it; the paste field
  is the way back.
- G2: the command works in Aviary's pseudo terminal with a short environment (`HOME`,
  `USER`, `LOGNAME`, `SHELL`, `LANG`, `LC_*`, `TMPDIR`, `TERM`, `PATH`), not a login shell.
- G3: with one variable set, Claude Code asks nothing new.
- A real request with either way through the gateway.
- Left by ruling: the Test button of specification 12.7, the model list of R4.
- Known and left: one stored credential record that cannot be read refuses every start
  (it fails closed), and a run's record does not name the sign-in way it took. So after you
  store a second way, check which way the next run takes (step 8) or set "Sign-in".

## 27. Context plan, stage 3: managed settings per run, the hook set, the agent's files (5 December 2026)

Install the new preview first. The XPC protocol is 22 and the guest protocol is 6, so the
app, the CLI and the daemon must all be the new ones, and the first run start builds a new
image (about as long as the first build was). Nothing in this section was run in the real
app, in a real VM, as root or with the real Claude Code.

The file the agent cannot change:

1. Start a run with nothing set. In the VM: `ls -l /etc/claude-code/managed-settings.d/`.
   Expected: `50-aviary-run.json`, owner root, mode 0644, content `{}`.
2. As the agent's user try `echo x >> /etc/claude-code/managed-settings.d/50-aviary-run.json`.
   Expected: refused.
3. Set "MCP servers" to one server of the project (section 25, step 2) and start the run.
   Expected: the file holds `allowedMcpServers` with that name and
   `allowManagedMcpServersOnly: true`. In the agent, add another server with
   `claude mcp add` and start the agent again in the VM. Expected: `/mcp` still lists only
   the allowed server.
4. Clear the list and start the run again. Expected: the file is `{}` again.

The hook set:

5. `aviary settings set <project> run.agent.hookSet aviary-context` (or "Hook set" in the
   Settings tab, group Agent) and start the run. Expected: the file of step 1 holds a
   `hooks` block with `aviary-guest hook cap-output`; in the agent `/hooks` shows one
   PostToolUse hook that cannot be removed.
6. Ask the agent to run `seq 1 20000`. Expected: the agent sees the first and the last
   lines and the line `[Aviary cut N bytes of this output]` between them. A short command
   is unchanged.
7. Set the key to a name the agent does not have. Expected: refused at the save, with the
   list of the names.
8. Set the key back to `none`. Expected: the next run has no `hooks` block.

The agent's files:

9. In a running run open the Context tab, section Parts, "Files of the agent", and press
   Load. Expected: the nine entries of Claude Code (user memory, project memory and so on).
   An entry with no file says "not there". Nothing loads before you press the button.
10. Click a file. Expected: a sheet with the text in a fixed-width font, selectable.
    Markdown is not rendered and no link can be clicked.
11. Open a file over 256 KiB. Expected: the line "Showing the first N of M bytes".
12. In the VM make a link `~/.claude/CLAUDE.md -> /etc/shadow` and press Reload. Expected:
    the entry says "refused"; nothing of the target is shown.
13. `aviary context <run> files` and `aviary context <run> show user-memory`. Expected: the
    same list, and the text on standard output. `--json` gives both as JSON.
14. `aviary context <run> show nothing`. Expected: the daemon's refusal in plain words.
15. Stop the run and press Reload. Expected: the daemon's line that the run is not running.

Not verified, and known limits:

- Everything above in the real app and a real VM. The checks were the unit tests of the
  Mac and the guest code, the build of the app and the render tests.
- The facts about Claude Code come from its documents of 5 December 2026, not from a run:
  it reads the folder `/etc/claude-code/managed-settings.d/`; `allowedMcpServers` with
  `allowManagedMcpServersOnly` limits the servers; a managed `PostToolUse` hook may replace
  a tool's output with `updatedToolOutput`, and with a wrong shape the output stays as it
  is. Steps 3, 5 and 6 show them. If step 6 shows the full output, tell the managing
  session which tool it was.
- The guest writes the file as root and reads the agent's files in a child process with the
  agent's user. The tests ran as a normal user on the Mac, so the change of user, the owner
  `root` and the refusal of step 2 were never exercised.
- The hook passes an input over 16 MiB on uncut (a recorded choice).
- The text of a file is shown without control, direction and invisible format characters;
  each is replaced by one mark. A file that is not UTF-8 text is shown with marks.
- Writing a file from the app is not built (P3 was granted for reading only).
- The copy step of the hook set into the app bundle (`project.yml`) ran in `make app`; that
  the installed app finds the file was not checked. Step 5 shows it.
- The sheet's layout was seen only in a render image, where the text sits lower than the
  header; look at it in the real window.

## 28. Context plan, stage 4: the model on this Mac orders suggestions, and the apply level (5 December 2026)

Install the new preview first. The XPC protocol is 23, so the app, the CLI and the daemon
must all be the new ones. The model on this Mac was asked for real in a test (it picked a
suggestion three times; the first call took about 3.5 seconds, the next about 0.6). Nothing
else in this section was run in the real app, with the real daemon or in a real VM.

The model orders the suggestions:

1. `aviary settings set <project> auto.provider local-model`. Expected: accepted (it was
   refused before).
2. Start a run and work until the Context tab shows two or more suggestions (for example
   pass the warn mark while tool output fills the context). Expected: under the suggestions
   the line "Ordered by the model on this Mac." The suggestions and their texts are the same
   as with `rules`; only the order can differ.
3. `aviary context <run>`. Expected: the same order and the same line. With `--json`:
   `orderedBy` is `local-model` and `orderFellBack` is `false`.
4. Open the Trace of the run. Expected: one `advisor` event per call of the model, with the
   provider `local-model`, the model version (like `macOS-27.2.1-26B131`), the bytes sent
   and the time taken. No task text and no file content in it.
5. Turn Apple Intelligence off in System Settings and look at the Context tab of a new run
   with suggestions. Expected: "The model on this Mac gave no order. This is the order of
   the rules." Turn it on again afterwards.
6. Set `auto.provider` back to `rules`. Expected: no line under the suggestions.

The apply level:

7. `aviary settings set <project> auto.context apply`. Expected: accepted.
   `auto.memory apply` and `auto.model apply` are still refused.
8. Make sure `run.context.size` is not set to a number at any level. Run the agent in the
   project until a suggestion offers a context size (for example "the run never came near
   its limit"), and let the run complete.
9. Start a new run of the same project and agent. Expected: the Context tab shows "Aviary
   set the context size of this run to N tokens, from the numbers of the last completed
   run." with an Undo button, and the run's size is N. `aviary context <run>` prints the
   same line with the undo command.
10. Press Undo (or `aviary context <run> undo <suggestion id>`). Expected: "Undone";
    `aviary settings get <project> auto.context` gives `suggest`; this run keeps its size
    until it ends; the next run starts with the size you set or the agent's own.
11. Undo again from the CLI. Expected: "Nothing to undo: this was undone before."
12. Set `run.context.size` to a number for the project, set `auto.context` to `apply` again
    and start a run. Expected: your number is used and nothing is applied.
13. Start a run of an agent without a size control. Expected: nothing is applied.

To ask the real model again in the tests:
`AVIARY_REAL_MODEL=1 swift test --filter LocalModelRankerRealTests`.

Not verified: steps 1 to 13 in the real app and daemon; the write of the project file by
Undo (tested with a stand-in for the settings writer); a Mac without Apple Intelligence
(the fallback was tested with a stand-in for the model).

## 29. Premium plan, phase A: the faults of the first test (5 December 2026)

Install the new build first: `make install-preview`.

| Step | Do | Expected |
|---|---|---|
| 29.1 | In Terminal: `aviary sign-in` | A list of the ways. The first row is marked with `>`. A line under it says how to move |
| 29.2 | Press Down and Up, then Esc | The mark moves and wraps at the ends. Esc leaves with "no way was chosen; nothing was stored." The cursor is visible again |
| 29.3 | `aviary sign-in` again, move to the subscription way, press Enter | "Running: claude setup-token", then Claude's own page in the terminal. It does not hang. After it ends Aviary reads the token and stores it |
| 29.4 | `aviary sign-in`, press `1` | The first way is chosen at once |
| 29.5 | `aviary sign-in | cat` | The plain list of before, no question |
| 29.6 | In the app: Settings, Credentials, "Sign in" on the subscription way | A terminal with one "Cancel" button. No "Store", no "Secret" field |
| 29.7 | Approve in the browser | The terminal closes by itself. The row reads "Signed in with Claude subscription" and has one "Sign out" button |
| 29.8 | "Sign out", then "Paste a token instead" | One field with "Save" and "Cancel". The terminal is not shown with it |
| 29.9 | "Sign in", then "Cancel" while the command runs | The terminal closes. Nothing is stored |
| 29.10 | Remove the app's preference and open Setup: `defaults delete com.iraven.aviary.preview aviary.setup.agent` (the bundle id of your install), then Aviary, Setup | The first step is "Choose your agent". The image step and the credential step say "Choose your agent first." until you press "Use Claude Code" |
| 29.11 | Look at the sidebar | Dashboard, Runs, Review, Images, Settings. No "COMING SOON", no Gateway, no Timeline |
| 29.12 | Quit Aviary, `make install-preview`, start a run without `--net open` (profile `strict`), type a prompt | Claude Code answers. No "Please run /login", no `field context_management (unknown field)` (amendment C52) |
| 29.13 | Open Claude Code on this Mac once so its sign-in is fresh. Then Aviary, Settings, the agent's sign-in: on "Claude Code on this Mac" press "Use this sign-in" | macOS may ask once to let Aviary read the item "Claude Code-credentials"; choose "Always Allow". The way becomes the current one. No field to paste a token |
| 29.14 | Start a run and type a prompt | Claude Code answers. No macOS prompt at the start of the run |
| 29.15 | In a terminal: `aviary sign-in`, choose "Claude Code on this Mac" | No question for a token. The line "Aviary now uses the Claude Code sign-in of this Mac. It reads it at each run start and keeps no copy." |
| 29.16 | If you chose "Deny" or "Allow" (once) in 29.13, start a run | The run does not start and says "macOS did not let Aviary read the Claude Code sign-in. Choose the way again in Settings or with aviary sign-in." |
| 29.17 | Keep a run open for longer than the life of the token (several hours) and type a prompt | Claude Code still answers (the token is read again before it ends). If Claude Code on the Mac was not opened in that time, a line in the Timeline asks to open it once |

Not verified: every step above in the real app and a real terminal. The picker's key reading
was tested as a state machine, not at a real terminal. `claude setup-token` was not run. The
bundle id in step 29.10 was not checked against the installed preview. Step 29.12: the
schema was tested with built bodies, not with a real request of Claude Code; another new
field would be refused the same way, and the message names it.
Steps 29.13 to 29.17: the real Keychain was never read in a test. Open questions for the
real run: whether macOS asks at all for an item that Claude Code made, whether the read
without a prompt works after "Always Allow", and whether Claude Code writes a new token to
the item while a run is open.

## 30. Premium plan, phase B: the new look (5 December 2026)

Use the build of section 29. Look at each page in light and in dark mode.

| Step | Do | Expected |
|---|---|---|
| 30.1 | Look at the sidebar | Groups WORK and ENVIRONMENT, a coloured tile per row, Settings at the bottom. The Runs row shows the count of active runs |
| 30.2 | Close the sidebar with the chip in the top row | The sidebar closes fully. No rail and no icon stays; the page takes the full width. The chip opens it again |
| 30.3 | Dashboard and Images | Stat tiles with a coloured tile, rows that light up on hover, pill buttons. "Build" shows a spinner while the image builds and one line at the end |
| 30.4 | Settings and Setup | Capsule toggles, every field with a border, credential rows as cards with a chip "Stored", "Old slot" or "Not set". After a save, a link and a removal one green line says what happened. With an empty field "Save" gives a neutral line, not a red one |
| 30.5 | Settings, Data, clear the ended runs | One line with the result in the tone of the result |
| 30.6 | Runs, the list | Runs as row cards. The search field and the filters have a border |
| 30.7 | Runs, the Terminal tab | One framed card: Play, Stop and Pause in its top bar, the state line at the bottom, the shell tabs as chips in the lower part. The terminal fits the card |
| 30.8 | Runs, the session panel on the right | On top: the model, the context window as a bar with "N of M tokens", the effort as a bar from green to red with blue in the middle. The groups Run, Network and Agent are closed and open with a click |
| 30.9 | Change the effort in its picker | The bar shows the new level. "Default" shows grey steps |
| 30.10 | Runs, the Network tab, a live run that makes requests | The map of Preen: glowing points that breathe, a ring from a place when a request goes there, the host's line on hover. The list under it is as before |
| 30.11 | Turn on Reduce Motion in System Settings and look again | The map and the hover effects stand still |
| 30.12 | Runs, the Context tab | A segmented bar with a legend; suggestions and files as row cards |
| 30.13 | Review: open a change set, press "Apply" | File rows as row cards, the diff in one card. "Apply" shows a spinner and takes no second click. "Discard" is red and asks first |
| 30.14 | Runs, the Changes, Memory and background task views | Row cards, pill buttons, an empty state with a title and one sentence |
| 30.15 | Move through a page with Tab and with VoiceOver | Every control has a visible focus ring and reads its name. A busy button still reads its name |

Not verified: every step above in the live window. The look was checked in render images
and in unit tests of the components only. Render images cannot draw a spinner or a text
field, so busy buttons and fields were not seen. Materials, hover, motion, Reduce Motion,
focus rings, menus and VoiceOver were not exercised.

Not built: the cost mark of a model (2x, 10x). The agent's definition holds no prices and
the agent's API gives none; the mark shows only when prices are there.

## 31. Premium plan, phase C: the pages for all agents and Review as merge requests (5 December 2026)

Install the build first. From the repository root:

```sh
scripts/reinstall-preview.sh --from .build/installer/phase-c/Aviary.app
```

It quits the app, removes a background service that was left behind, replaces
`~/Applications/Aviary.app` with the build that passed the gate of phases A to C (kept in
`.build/installer/phase-c`, so later work in the tree does not change it) and opens it.
Without `--from` it builds the tree as it is now. It keeps the images, runs and settings of the
preview. With `--wipe-data` it also deletes `~/.aviary-preview` and
`~/Library/Application Support/Aviary Preview`, so the base image must be built again.

Do at least two runs with network use and file changes before the steps, one of them ended.

| # | Step | Expected |
|---|------|----------|
| 1 | Look at the sidebar. | A group "All agents" with Activity and Network, between Work and Environment. |
| 2 | Open Activity. | Tiles with the totals per agent (runs, requests, tokens, cost when the agent reports it). Below, the steps of all runs, newest first, each with the agent's badge, the project and the run's title. |
| 3 | Choose a time range, an agent and a project. | The list and the tiles change with each filter. "Load more" at the end brings older steps. |
| 4 | Click a row of Activity. | The Runs page opens at that run. |
| 5 | Open Network. | The world map with the places all runs reached, and the list of hosts with the agents that reached each, the requests and the blocked count. |
| 6 | Choose "Blocked", then an agent. | Only blocked hosts, then only that agent's hosts. The link to the network rules opens Settings. |
| 7 | Open Review. | One row per finished run with changes, grouped by project: agent badge, files, lines added and removed, and a state (Open, Applied, Partly applied, Discarded). Open ones first. |
| 8 | Click an open row. | The review opens: the file tree at the left with folders, the diff at the right. |
| 9 | Mark two files "Viewed". | The line "2 of N viewed" follows. Selecting a file does not mark it. |
| 10 | Untick one file, press "Approve and apply". | The button names the count of ticked files. Only those reach the project folder; the file left out does not. No VM starts. |
| 11 | Go back to Review. | The row's state is Applied or Partly applied. |
| 12 | In a terminal: `aviary activity --since 24h`. | The totals per agent, then a table of the events. `--json` prints valid JSON. |
| 13 | `aviary network --blocked`. | The blocked hosts of all runs, with the agents that reached them. |
| 14 | `aviary review`. | The finished runs with changes and their state. `aviary review <run>` opens the Review window as before. |

Not verified by the managing session:

- The live window of phases B and C: clicks, scrolling, the look on the real screen. The
  pages were checked with model tests and pictures only.
- The new call `allEvents` against the real daemon with real runs, and the CLI lists in a
  real terminal.
- VoiceOver on the new pages.

Known limits:

- The counts of Activity and Network cover the events loaded so far, not all history.
- DNS lookups are not counted as requests on the Network page and in `aviary network`.
- `aviary network` sorts hosts by requests; the app sorts by newest.
- A time can read "50 min 0 s ago" in the Review list.
- The cost mark of a model is not built: the agent gives no prices.

## 32. Golden images (premium plan, phase E)

Use a real project that is registered in Aviary, and a built base image of Claude Code.
Every step needs a real VM.

| # | Step | Expected |
|---|------|----------|
| 1 | Open Images. | One base image per agent. Today's base shows under Claude Code and was not rebuilt. |
| 2 | Pick a registered project and the agent Claude Code, then press New. | A sheet with a terminal, a prompt as root, and the project at its own path. |
| 3 | In the terminal run `apt-get install -y jq`, then `touch <project>/marker`. | Both work. The marker appears only in the VM, not in the project on the Mac. |
| 4 | Type the tag `backend` and press "Create golden image". | A step bar, then one line "Saved v0.0.1 (backend)". The row shows agent, project, tag, version, size and date. |
| 5 | Start a run in that project. | The run says it uses golden image v0.0.1. `jq --version` works. `<project>/marker` from step 3 is not there. |
| 6 | Press Edit on v0.0.1, run `echo x > ~/.npmrc`, then press Create. | A list that names `/root/.npmrc` and a "Create anyway" choice. Cancel, delete the file, press Create: v0.0.2 with the tag `backend`. |
| 7 | Press New again, with no tag. | Version v0.1.0. |
| 8 | Rename the tag of v0.1.0 to `frontend`. Then run `aviary run --image-tag frontend` in the project. | The run uses v0.1.0. |
| 9 | Run `aviary run --image-tag nope`. | The run fails with one sentence that names the tag. |
| 10 | In the run's Settings, set "Golden image for this project" to None. Start a run. | The project image or the base image is used. |
| 11 | Press Edit, run `usermod -aG sudo agent` in the terminal, press Create. | Refused, and no "anyway" choice. |
| 12 | Delete v0.0.1: answer No first, then Yes. | The row is gone and the free space grows. |
| 13 | Run `aviary image golden list | cat`. | Plain text with no colour. |
| 14 | Rename the project folder in Finder, register it again, start a run. | The run says the golden image was made for another path and uses the base image. |

Not verified by the build:

- Nothing of golden images ran in a real VM.
- The session sheet of the app was not opened by hand.
- The Settings row "Golden image for this project" shows only a choice saved in that window,
  because no daemon call reads the saved choice back.
- A session VM has no Rosetta.

## 33. The CLI in a real terminal (premium plan phase D)

Use a real terminal window (Terminal or iTerm) with colour. Install the build first. Have at
least one run, and one credential slot you can lose (make it with `aviary credential set`).

| # | Step | Expected |
|---|------|----------|
| 1 | Type `aviary` with no words. | A full-screen home with the runs and their state, the images and the sign-in state. |
| 2 | Press the arrow keys, then Enter on a run. | The arrows move the selection. Enter attaches to that run. |
| 3 | Back on the home, press S on a run. | A question "Stop run ...?" with No first. Enter alone stops nothing. Choose Yes to stop it. |
| 4 | Press R. | The lists reload. |
| 5 | Press Esc. Start again and press Ctrl-C. | Each one leaves the home. The terminal is restored: the cursor shows, no stray characters, the shell works as before. |
| 6 | Run `aviary --plain`. | No colours, no motion and no form. The output is plain text. |
| 7 | Run `aviary | cat`. | The same plain text. No colour codes and no form. |
| 8 | Run `aviary credential remove <slot>`. | A choice with No first. Enter alone removes nothing. Esc and Ctrl-C also remove nothing (amendment C57). |
| 9 | Run `aviary credential remove <slot> --yes`. | The slot is removed with no question. |
| 10 | Run `aviary credential remove <slot> | cat` for a slot that exists. | Nothing is removed. The message names the flag `--yes`. |
| 11 | Run `aviary sign-in`. | A list of sign-in ways. Arrow keys move, Enter picks one. |
| 12 | Run `aviary settings set <run> run.agent.effort` with no value. | A choice form of the allowed values, with the current one selected. Enter saves it. Esc saves nothing and says so. |
| 13 | Run a slow action, for example `aviary image build`. | A spinner shows only after about 300 ms. A fast action shows no spinner. |
| 14 | Open a form (step 11) and press Ctrl-C. | The form closes. The cursor shows again and the shell works. |
| 15 | In zsh run `aviary completion install`, add the line it prints to `~/.zshrc`, open a new shell. Type `aviary run --image-tag ` and press Tab. | The golden image tags of the project are offered. |
| 16 | Do step 15 in bash with `aviary completion install --shell bash`. | The same tags. Run ids are offered after `aviary settings list `. |
| 17 | Do step 15 in fish with `aviary completion install --shell fish`. | The same tags. |

Not verified by the build:

- No real terminal was used. The forms and the home were tested with a fake terminal.
- Fish completion was not exercised.
- The signal path (Ctrl-C and the restore of the terminal) was tested only with a fake
  terminal.

## 34. Codex (premium plan, phase F)

You need: an OpenAI API key with a small spend limit.

1. In Setup, choose Codex. Paste the key. Setup says the key is stored.
2. Build the Codex base image (Images page, or `aviary image build --agent codex`).
   The build log ends with "codex-cli 0.174.0". If it fails at the download,
   copy the refused host from the log: the GitHub asset host must be added.
3. Start a run: `aviary codex run`. Codex opens without a sign-in prompt and
   without a "trust this folder" prompt. If either shows, note its text.
4. Ask it to list the files and make a one-line change. It asks before the
   command (skip is off). Approve.
5. Inside the run, `printenv OPENAI_API_KEY` starts with avx_ph_, not sk-.
6. Activity page: the run shows requests to api.openai.com /v1/responses,
   all allowed. Note every refused request: its host and path
   (expected none; WebSocket, /v1/models or /compact means a change).
7. Context tab: user, assistant, tool call and tool result appear, with token
   counts. Note any "unrecognized" rows.
8. Stop the run. Start it again with Resume. Codex goes on with the same
   conversation.
9. Set the effort to "high" in Settings and start a run. It starts; note an
   error if the level is refused.
10. Turn skip permissions on. Codex no longer asks.
11. Ask Codex to search the web. The request is refused by Aviary with
    a clear message, and Codex goes on.
12. Check that Claude Code runs still work as before (one short run).

## 35. Install from the disk image and the new interface (start here)

Do this first; the other sections of the premium plan test the app it installs.

| # | Step | Expected |
|---|------|----------|
| 1 | In the repository root run `scripts/clean-reinstall.sh --remove-only`. It shows the list and asks for `yes`. Then run `scripts/install-aviary.sh`. For the first command: add `--dry-run` to see the list only, add `--all` to also remove `~/.aviary`, `~/Library/Application Support/Aviary` and the Keychain items of Aviary. Add `--yes` to skip the questions. | The dry run lists what it would remove and removes nothing. The first command removes both app copies, the preview data (a locked base image too), the launchd jobs, caches and the shell block. The second builds the app if needed, makes the disk image and opens it; it refuses while a copy of Aviary is still installed. It never calls sudo. If `/Applications/Aviary.app` belongs to root, it prints `sudo rm -rf /Applications/Aviary.app` and stops. Run that line yourself, then run the script again. |
| 2 | In the disk image window, drag Aviary onto Applications. Eject the image. Open Aviary from `/Applications`. | No administrator password is asked. Aviary opens. If you open it from the disk image instead, it shows "Drag Aviary to your Applications folder, then open it from there." and starts no service. |
| 3 | On the first launch, read the setup window. | The window is titled "Set up Aviary" and says "Four short steps make this Mac ready for the first run." The steps are: Background service, The aviary command in Terminal, Linux base image, and the sign-in step. |
| 4 | At the command step, read it before you press anything. | It names the shell startup file (for example `~/.zshrc`) and shows the lines it would add. The button reads "Add the aviary block to <file>". "Skip" and "You can add it later in Settings." show too. Check the file: nothing changed before you press the button. |
| 5 | At the base image step, read the picker. | One row per base image, with one line each. The recommended one carries a "Recommended" tag and is selected. Press "Build Base Image" (needs the service running). |
| 6 | Finish or skip the sign-in step. Quit Aviary. Open it again from `/Applications`. | Only the panel under the menu bar icon shows. No window opens. |
| 7 | Read the panel cards. | Cards for Runs, Changes to review, Base image, Agents and Disk ("Free on this Mac's disk"). A Background service card shows only while the service starts or is away. |
| 8 | Press "Open Aviary" in the panel. Close the window. Click the Dock icon. | "Open Aviary" opens the window. The Dock click shows the panel, not the window. |
| 9 | Narrow the window to its minimum (777 pt). | The sidebar becomes a rail of icons. No label is cut. It opens again when you widen the window. |
| 10 | Open each page in turn. | Every page has the same backdrop. |
| 11 | Open the Dashboard with no run active. | No "Preview build" notice. |
| 12 | Start a run with an open network: `aviary run --net open` (`aviary claude-code run --net open` is the same for Claude Code). Look at the Dashboard. Then stop the run. | A notice titled "Open network" appears: "A run has an open network. Its traffic is not limited to the allow list, but Aviary records it. Your keys stay on this Mac, and the VM gets only placeholders." It goes when the run ends. |
| 13 | In a new terminal window run `aviary claude-code run`. | A run starts. No message says the daemon is unavailable. |
| 14 | Quit Aviary (panel, Quit Aviary). Start Aviary again and look at the pages while the service is away. | While the app starts the service, each page shows one line with a spinner: "Starting Aviary's background service". If it gives up, a card says "Aviary's background service is not running", gives the reason and "Pages fill in again once it answers.", and offers "Try again". No red error shows on the pages. |

Second way to install: `scripts/make-package.sh` builds a signed installer package. It
installs into `/Applications` and asks for an administrator password. The disk image is the
main way.

Notarization is your step. `scripts/notarize-package.sh <package>` works on a package. No
script notarizes the disk image yet. Without notarization the app opens on this Mac, and
another Mac may refuse it.

Not verified by the build:

- The live window, the panel and the Dock click.
- Opening the window from the panel when no window opened at launch.
- A real install from the disk image.
- A real removal with `scripts/clean-reinstall.sh`.
- A real daemon outage.
- Notarization.
- `scripts/make-package.sh` does not use `scripts/lib/sign-app.sh` yet.

## 36. The fixes of your first test (6 December 2026)

Install first: section 35, step 1 and 2. Steps 3 to 6 of section 35 are out of date: Setup now
builds no image and has a "Connect agents" step. Points 17 to 20 and the live permission mode are in section 37.

| # | Step | Expected |
|---|------|----------|
| 1 | Open Aviary for the first time. Go through Setup. | No base image step. A "Connect agents" step lets you choose one, several or no agents, and the sign-in way for each. On this Mac the Claude Code sign-in can be read from this Mac (point 1, 22). |
| 2 | On the last step press "Open Aviary". | Setup closes and the main window opens. The raven is one sharp image (point 6). |
| 3 | In a terminal run `aviary sign-in` and choose from the menus. | Each menu collapses to one line after the choice. The sign-in ends and stores the token; a pasted secret is read whole (point 4, 5). |
| 4 | Disconnect the agent in Settings, then run `aviary run`. | The command says no sign-in exists, offers it there, and starts the run after it (point 3). |
| 5 | Open Settings. | Tabs. Credentials has one group per agent with Connect and Disconnect (point 9). |
| 6 | Start a run with `aviary run --net blocked`. In the VM try `curl https://example.com`, then let the agent answer a prompt. | The curl fails. The agent works: only the hosts of its own service are reachable. The Network pages show the refused request (point 7). |
| 7 | Start a run with no permission flag. | The agent starts in "Allow all" mode. The run's page names the mode it started with. Changing the mode with shift+tab in the terminal does not show in Aviary yet (point 8, second part not built). |
| 8 | Open Activity in the "All agents" group. | Review sits above Activity. A row looks like a Timeline row, with chips for the agent and the session, and opens the same detail (point 10, 21). |
| 9 | Open Network in the "All agents" group after a run with traffic. | One row per host with a small timeline, bytes, count and last seen. The newest 20 rows show; more load on scroll. The map has points. Hovering a row rings its places. A click opens a sheet with the host's requests (point 11, 12). |
| 10 | Open a run's Network tab and hover a row. | Its place on the map is ringed (point 13). |
| 11 | Start a run in a project. Ask the agent to change a file. While it works, open Review. | The change shows, marked Live. Apply is off and a short line says the agent is working (point 15). |
| 12 | Wait until the agent's turn ends. Do not close the window. | Apply turns on without reopening the window. |
| 13 | Press Apply. Look at the file in the project folder. Then type a new prompt that changes the same file again. | The file in the project holds the change while the run goes on. A clear message shows and the window closes after a full apply, with a notice that offers Undo. The next live set shows only the new change (point 14, 15). |
| 14 | Type a prompt and press Apply at the same moment, a few times. | Either the apply is refused because the agent works, or the prompt waits until the apply has written. The file is never half written. |
| 15 | After an apply during a run, press Undo while the run goes on. | The file goes back and the change shows again as Live. |
| 16 | Apply during a run, stop the run, then press Undo. | Undo is refused. The message says to change the files back by hand or with version control. |
| 17 | Let the agent fix a fault it made itself and open Review. | The review shows the agent's own fix (point 16). |

Not verified by the build (tests ran against fakes only):

- Every step above in the running app, with a real VM, a real agent and a real daemon.
- `claude setup-token` with a real account, and the real Keychain.
- The `blocked` mode against real traffic.
- Scrolling and hover on the Network pages.
- Apply at a turn end with a real agent: whether the turn end and the start of the next turn
  reach the daemon in time.
- A submitted line that starts no turn keeps Apply off until the next turn ends (known limit).
- Live sync of the permission mode (point 8): see section 37.

## 37. Points 17 to 20 and the live permission mode (6 December 2026)

Install the newest disk image first (section 35, step 1 and 2). The base image must be built
again by this build: the live permission mode needs the new guest program. An older image
still starts a run, without the live mode.

| # | Step | Expected |
|---|------|----------|
| 1 | In a run's settings choose the model "Auto" and start a run with a prompt. | The run starts. Its settings and one "advisor" event name the model Aviary picked and why. The model does not change inside the run (point 17). |
| 2 | Open the context size control of a project. | Three choices: "Agent default", "Aviary decides (from the last run)" and a number. For Codex it says "Not available for this agent" (point 18). |
| 3 | Open the Context page in the sidebar. | The MCP servers of this Mac show per source (Claude Code, Codex), names only, no secret. Each has a way: off, copy or connect (point 19). |
| 4 | Set one http MCP server to "copy" and start a run. In the agent run `/mcp`. | The server is listed and answers. Its header is not readable inside the VM. |
| 5 | Set an MCP server that listens on this Mac's loopback to "connect", start a run with network mode `agent-mcp`, and use the server from the agent. | The agent reaches it. The run's Network tab shows the exchanges under rule `mac-loopback-<port>`. In any other network mode the server is not reachable. |
| 6 | Run `aviary mcp list`, then `aviary mcp set <name> off`. | The list matches the page. The server is gone from the next run. |
| 7 | Open the Memory page after a run in which the agent wrote memory. | The project's agent memory shows, read-only (point 20). |
| 8 | Link two projects on the Memory page and confirm each. Start a run in one, let the agent write memory, end the run. | A proposal shows on the Memory page. Accept writes it to the shared notebook; Refuse drops it; Undo takes an accepted one back. |
| 9 | Start a run in the other linked project. | The agent sees the notebook as a read-only copy (only on Aviary's base image). |
| 10 | Run `aviary memory list`, `aviary memory proposals`. | They match the page. |
| 11 | Start a Claude Code run with no permission flag and send one prompt. | The run's settings show "Now: Allow all" (or the mode the agent reports) beside "Started with" and "Next start" (point 8). |
| 12 | In the terminal press shift+tab once. Send a prompt. | "Now" follows the mode shown in the terminal, and one "Permission mode" event is in the trace. |
| 13 | While the agent is idle, choose another mode in the run's settings. | The page says it waits for the agent to confirm, then shows the mode the agent reports. The terminal shows the same mode. |
| 14 | Choose another mode while the agent works. | Refused with a short text. Nothing is typed. |
| 15 | Start a run without the skip flag (mode "Ask") and choose "Allow all" live. | Refused: the mode is not in this session's cycle. It applies at the next start. |
| 16 | Do step 13 for a Codex run. | Refused: "applies at the next start". |

Not verified by the build (tests ran against fakes only):

- Every step above in the running app, with a real VM, a real agent and a real daemon.
- The real `~/.claude.json` and `~/.codex/config.toml` (their shapes come from fixtures), a
  real MCP server, and a real run end with memory.
- Step 11 to 13 rest on three guesses about Claude Code that no trial checked: the hook input
  carries `permission_mode` (also at Stop), the shift+tab cycle is Ask, Accept edits, Plan
  (then Allow all only with the skip flag), and a press while idle changes the mode. If "Now"
  never shows, the first guess is wrong; if step 13 ends in another mode than you chose, the
  second is. Please tell the managing session which.
- Not built: the "Defaults" part of the Context page; a check that a copied stdio program
  exists in the image.

## 38. MCP on a fresh install, panel width and the token bar (6 December 2026)

1. On the MCP page, set a server to Copy, then to Connect. Expected: no "not valid here"
   error; the way stays after you leave the page and come back.
2. Open a run. Expected: the right panel is as wide as the run list on the left.
3. Start a Claude Code run and give it two prompts. Expected: under Tokens, a "Session" bar
   in four colours (Input, Cache read, Cache write, Output) with the total, the share "from
   cache", a number for each part, and under "By turn" one bar per prompt, newest first.

Not verified: the bar with a real agent's numbers (tests use fixed events). A call the agent
makes before its first prompt counts to turn 1.

## 39. The agent's guide and the subagent model with Auto (6 December 2026)

1. Start a Claude Code run with a model you choose (not Auto). Ask the agent: "What does your
   managed memory say about where you run?" Expected: it names the Aviary VM, the shared
   project folder and the gateway, and nothing about saving tokens.
2. Start a run with model Auto. Ask the same. Expected: the same note plus the section
   "Working with fewer tokens (model Auto)".
3. Steps 3 and 4 are replaced by section 52 (amendment C81): Aviary no longer sets
   `CLAUDE_CODE_SUBAGENT_MODEL`.

Not verified: none of this ran in a VM; tests check the files and the variable the daemon
sends. A project image or a custom image gets no note.

## 40. Session panel: Auto effort, subagents, turn colours and cost (6 December 2026)

1. Open a run and look at the right panel. Expected: its margin is the same on the left and
   the right, about twice the sidebar's.
2. Start a Claude Code run with model Auto. Expected: the model reads "Auto · <model>" once
   chosen; Effort reads "Auto", has no menu, and the model name stands small beside it.
3. Start a run with a chosen model and effort. Expected: the effort menu works as before, with
   the model name beside the bar.
4. Ask the agent to give two searches to subagents. Expected: a Subagents group appears with
   one row each: name, a dot that is coloured while it runs, the effort bar and the model.
5. Look at Tokens. Expected: the session bar with its four-part legend, then "By turn": one bar
   with a colour per turn, the cost at API prices, and a short list of the newest turns.

Not verified: none of this ran in a VM; tests check the price table, the subagent rows from
recorded events, and the panel render.

## 41. Timeline and Network show the newest turn first (6 December 2026)

1. Open a run with many turns, tab Timeline. Expected: only the newest turn, under its "Turn N"
   line. Scroll to the end. Expected: "Loading the turn before…" shows, then the turn before
   appears below its own "Turn N" line.
2. The same on the Network tab: rows grouped under "Turn N" lines, one turn at first, the next
   on reaching the end.
3. Click a mark of an older turn in the lanes. Expected: the list opens down to that turn and
   scrolls to the row.
4. Drag a span on the lanes. Expected: every row of the span shows, with no paging.
5. A long run scrolls smoothly in both tabs.

Not verified: smoothness on a very long real run; tests check the paging rules only.

## 42. Failures show as a toast (6 December 2026)

1. Stop the daemon, then open Runs and try an action. Expected: no red line at the top of the
   page; a small box rises from the bottom with the message and goes away after about 4
   seconds. A click closes it sooner.
2. The same on Review, Memory, Context and Images.

Not verified by hand: the motion itself; the tests check that the pages still build and draw.

## 43. Model and context size as steps, the real effort, the raven (6 December 2026)

1. Open a Claude Code run's session panel. Expected: Model is a step bar, cheapest left
   (Haiku, Sonnet, Opus, Fable); clicking it opens the menu.
2. Pick Sonnet. Expected: the second step fills; it holds from the next start.
3. Context size row: pick 200K. Expected: the 200K step fills; with the Auto model the row
   says Auto and is locked.
4. Start a run with model Auto and send a prompt. Expected: Effort says "Auto · <level>" and
   fills that step. Not verified: whether Claude Code sends the effort on each request; if
   the row stays "Auto" with no step, it does not.
5. Inside the run ask "what does /etc/claude-code/CLAUDE.md say?". Expected: the sandbox note
   and the token habits, also without Auto.
6. Sidebar: the raven at the top is clearly drawn, with thicker lines.
7. Network page: open a host, click a request. Expected: "Loading the event." for a moment,
   then the detail; never "no longer kept in memory". Aviary deletes no event unless you
   delete its run.

## 44. Auto picks the model, the panel names it, drop errors as a toast (6 December 2026)

1. New project, model Auto, prompt "fix the typo in README". Expected: the panel says
   "Auto" with two coloured steps, and "Auto chose Sonnet: this project has no earlier run,
   so Aviary starts at the middle price. It moves up when a run does not finish and down
   after light runs."
2. Same project, prompt "design the sync layer". Expected: "Auto chose Fable: the task asks
   for design or complex work."
3. Session panel order: Context window, then Model with the full name beside it (never one
   letter) and the price steps under it, then Effort directly under Model with only the
   effort word ("High", "Auto · high"), no model name.
4. Pick a model from the Model menu. Expected: the name beside Model changes to it.
5. Open an interrupted run and drop a file on the page. Expected: no red line at the top; a
   toast rises from the bottom: "Files can be added only while the run is running. Press
   Play to resume it." Drop again. Expected: the toast shows again.

## 45. Panel boxes at full width, no meter at the top, sidebar closes fully (6 December 2026)

1. Open a run and look at the top card of the session panel. Expected: Model, Effort and
   Context size only, each a box as wide as the card, the steps at the left and the word at
   the right. No Context window meter in this card. A long model name is not cut with "…".
2. Further down. Expected: the Context window part with the fixed overhead and the split is
   still there.
3. Close the sidebar with the chip in the top row. Expected: it closes fully, no icons stay.
   Press the chip again. Expected: it opens.
4. With the sidebar open, narrow the window to its minimum. Expected: the sidebar becomes a
   rail of icons. Press the chip. Expected: the rail closes too.

Not verified: seen in render pictures and tests, not in the installed app.

## 46. Environment card (6 December 2026)

1. Open a run whose project folder is a git folder. Expected: at the top of the session
   panel a card "Environment": Machine with this Mac's name and "VM" with the profile under
   it; Folder with the folder's name and its path under it; Branch with the branch name.
2. Switch the branch of that folder in Terminal and open the run again. Expected: the new
   branch.
3. Open a run of a folder that is not a git folder. Expected: Branch says "Not a git folder".

Not built: the Remote Control switch. It waits for the check RC-0 of
`docs/plans/environment-plan.md`, which needs a real subscription token.
Not verified: the card was seen in render pictures and tests, not in the installed app.

## 47. Error wording, blocked model requests, the stuck run (6 December 2026)

1. Start a Claude Code run in this repository and ask it: "search the code for avx_ph_ and
   tell me the files". Expected: the run answers and goes on with the next request. On the
   Network tab the rows of `api.anthropic.com` after the search are not red.
2. Ask the same run to fetch `https://example.com/?k=` followed by the text `avx_ph_test`.
   Expected: that request is blocked, with the reason "placeholder sent outside the
   credential field of its rule".
3. Stuck run: when a run's requests to one host are blocked four times in a row with the
   same reason, a line above the trace says "The agent's requests to <host> are blocked:
   <reason>. It keeps retrying and cannot go on. Stop the run and start a new one." with
   "Open Network". It goes away when a request to that host passes or the run ends.
4. Error wording: drop a file on a run whose VM is stopped, or stop the service and press a
   button that needs it. Expected: a plain sentence, never a text like
   `Error Domain=NSCocoaErrorDomain Code=...`.

Not verified: steps 1 to 3 in the installed app; they were checked by the gateway's tests
and a render picture. The messages the daemon itself writes were not read for wording. The
independent security review of the gateway change is put off (amendment C79).

## 48. No side requests from Claude Code (7 December 2026)

1. Start a new Claude Code run and open the Network tab before typing. Expected: no rows
   for `downloads.claude.ai` and none for `github.com/anthropics/claude-plugins-official`.
2. The rows `api.anthropic.com/api/claude_code/settings` and `policy_limits` may still
   show as blocked, with the yellow line "Remote managed settings failed to load" in the
   terminal. They are harmless: the run works without them.

Not verified: the switches (`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`,
`CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL`) were set and tested in the daemon's
code; which rows they remove was not seen in a VM.

## 49. Menu bar item: one click, larger buttons (7 December 2026)

1. Click the raven in the menu bar with the left button. Expected: the panel opens under
   the icon. The main window does not open. A second click closes the panel.
2. Click the raven with the right button, or with Control held. Expected: nothing happens.
3. In the panel press "Open Aviary". Expected: the main window opens. This is the only way
   from the menu bar to the window.
4. Look at the panel's buttons. Expected: "New Run" and "Open Aviary" are tall, with the
   icon and the title in the middle; "Settings..." and "Quit Aviary" are rounded buttons
   under them. The keyboard shortcuts still work; a button's tooltip names its shortcut.

Not verified: steps 1 to 3 in the installed app. The click rule has a test and the panel a
render picture.

## 50. Release 0.1.1: live permissions, Settings grid, registries, terminal copy (7 December 2026)

1. In a running Claude Code run, open the session panel, Network, and press "Switch to Open".
   Expected: the dialog closes and the mode shows Open.
2. Select text in the agent's terminal with the mouse, then change the agent permission in
   the panel. Expected: the change is not refused for unsent text.
3. Open Settings and a run's Settings tab in a wide window. Expected: short cards share a
   row, two or three by width; lists, folders and ports keep the full width.
4. In a run with the allowlist, open the session panel, Network. Press "Allow package
   registries". Expected: PyPI, npm and GitHub hosts join the Allowed list; the button
   goes away. `pip install requests` in the VM works.
5. In Claude Code, select text with the mouse (no Option key), wait for "sent ... via OSC
   52", then press Command-V in another Mac app. Expected: the text pastes and the run page
   shows "The agent copied". A drag that ends outside the terminal counts too.

Not verified: steps 1, 2, 4 and 5 in the installed app; they have model and gate tests. If
step 5 fails, run `log show --last 5m --predicate 'subsystem == "com.iraven.aviary" AND
category == "clipboard"'` to see the refusal reason. Open: an independent security review
of amendment C80 (the three-second window and the drag that leaves the view).

Logs (release 0.1.2): after a switch in the session panel, run `log show --last 5m
--predicate 'subsystem == "com.iraven.aviary"'`. Expected: a line "network switch to ...
sent" from the app and "setNetworkMode ok" (or "refused" with the reason) from the daemon.

## 51. Logs at every level (8 December 2026)

1. Use the app for a few minutes: start a run, switch the network mode, add a host, stop
   the run.
2. Run `scripts/collect-logs.sh 10m` from the repository.
   Expected: a file with lines in the categories `app`, `client`, `api`, `runs`, `vm` and
   `gateway`. Each change shows twice: `app <call> ok` and `daemon <call> ok`. A blocked
   request shows as `run <id> proxy: request to <host> blocked`.
3. Search the file for a secret or a file name. Expected: none.

Not verified: the lines in the installed app. The tests wrote `vm`, `client`, `app`,
`session-settings` and `clipboard` lines, seen with `/usr/bin/log show`.

## 52. Auto: the agent chooses each subagent's model; a resume can step up (8 December 2026)

Amendment C81.

1. Start a Claude Code run with model Auto. Ask it to search the project with one subagent and
   to review the design of one module with another. Expected: the panel's subagent list shows
   a cheap model (Haiku) for the search and a stronger one (Opus) for the review.
2. In that run, ask: "Run `echo $CLAUDE_CODE_SUBAGENT_MODEL`". Expected: an empty line.
3. Resume a run that used Sonnet with the task "design the new storage layer". Expected: the
   panel says "Auto chose Fable" or "Auto chose Opus" (the strongest model of the list), with
   the reason "the task asks for design or complex work".
4. Resume the same run with a plain task, such as "fix the typo". Expected: it keeps Sonnet,
   "kept from the run this one resumes".
5. Run `scripts/collect-logs.sh 10m` and search for `auto model`. Expected: one line per run
   start with the model, the reason, the effort and the context size.

Not verified: none of this ran in a VM. Tests check the guide text, the start arguments of a
resume and the `auto` log lines. Whether the agent follows the guide is up to the model.

## 53. "Allow package registries" covers every common language, Ubuntu, GitHub and GitLab (8 December 2026)

1. Start a run in allowlist mode. In the session panel press "Allow package registries".
   Expected: 66 hosts join the Allowed list, among them pypi.org, registry.npmjs.org,
   crates.io, proxy.golang.org, rubygems.org, repo.maven.apache.org, api.nuget.org,
   packagist.org, archive.ubuntu.com, github.com, `*.githubusercontent.com` and gitlab.com.
2. In the run, ask the agent to install one package each with pip, npm, cargo, go, gem and
   apt, and to clone one public repository from GitHub and one from GitLab over HTTPS.
   Expected: each works, and the Network page shows no refused rows for them.

Not verified: no VM run. A test checks that every host is valid and gets its own rule id.
Some tools also fetch from hosts not on the list (a mirror, a CDN); the Network page names
them, and they can be added by hand.


## 54. The version beside the name (0.1.5)

1. Open Aviary with the sidebar open.
   Expected: "v0.1.5" stands in grey beside "Aviary" at the top of the sidebar. It matches
   the version in Settings, About.

Not verified: seen only in a render test, not yet in an installed 0.1.5.

## 55. Next version, stage T and A (11 December 2026)

Amendment C82 and stage T of `docs/plans/next-version-plan.md`.

1. Open a run and its Timeline tab, freshly opened.
   Expected: the timeline opens in the Duration view.
2. Open the session panel of a run.
   Expected: an "Environment" block shows the machine, folder, files, branch, network, model
   and effort. The panel has no model, effort or context size ladder.
3. Open the Context tab of a run.
   Expected: no advice cards, and no "Compact now" or "Clear" button. The chart and the meter
   stay.
4. Open Settings in the app.
   Expected: no Context row and no Auto row.
5. In Terminal, run `aviary run --model auto`.
   Expected: the run is refused with: "auto is no longer a model; leave the flag out to use the
   agent's default".
6. In a project, set `auto.model: suggest` in its configuration file, then start a run.
   Expected: the run starts. Its warnings say: "auto.model is no longer used and was ignored."
7. Start a long run that makes much network traffic, for example a large package install.
   Expected: the run finishes, and aviaryd keeps running. (Fix in commit a9b811a: each record
   reader thread has an 8 MiB stack.)

Not verified: the VM image name and the guest OS are not shown in the Environment block. They
are not in the run's data.

## 56. Next version, stage B: the agent guide (11 December 2026)

Amendment C83.

1. Start a Claude Code run. Ask it: "What does your Aviary guide say?"
   Expected: it names the project path, says the project is a copy you review, names the
   network mode, and says it should ask, not work around a block.
2. Start a Codex run and ask the same.
   Expected: the same facts. Codex reads them from `~/.codex/AGENTS.md` in the VM.
3. Start a run with a forwarded port and a further folder.
   Expected: the guide names the port and the folder, and says the folder is read-only.

Not verified: no live Codex run read the guide yet (spike SB-1 was a desk check). Step 2 checks it.

## 57. Next version, stages C and D (11 December 2026)

Amendments C84 and C85 and stages C and D of `docs/plans/next-version-plan.md`.

1. Start a run in allow-list mode. Ask the agent to run `aviary-request host example.com --reason "test"`.
   Expected: a dialog appears for example.com and shows the reason "test" under "The agent says:".
2. Click "Allow for this session".
   Expected: the agent's command ends with `allowed`, and `curl https://example.com` in the VM works in this run.
3. Start a run in allow-list mode. Ask the agent to run `aviary-request host example.com`. Click Deny.
   Expected: the command ends with `denied`, and curl is still refused. A second request for
   example.com in the same run is refused at once and shows no dialog.
4. Start a run in allow-list mode. Ask for example.com and click "Allow once".
   Expected: curl works at once. After 10 minutes the rule is gone: curl is refused again and a new
   request shows a dialog.
5. Leave a request open without answering it, and look at the menu bar icon.
   Expected: the icon shows a dot while the request is open. The dot goes when you answer it.
6. In Terminal, while a request is open, run `aviary access list`.
   Expected: the open request is listed with its id, run, kind, target and source.
7. In Terminal, run `aviary access answer <request id> session`.
   Expected: the request is answered, and the agent's command ends with `allowed`.
8. Open the Network tab of a run in open mode with a block list. Add a host to the block list.
   Expected: the editor shows "Applies from the next run". A host on the list is refused in the next run.
9. Open the Network tab of a run in allow-list mode.
   Expected: the block list editor is there, with the same note "Applies from the next run".
10. In Terminal, run `aviary network block <run> <host>`, then `aviary network unblock <run> <host>`.
    Expected: both commands succeed. The change applies from the next run.

Not verified:
- Folder requests add nothing yet. No test step can show a folder answer working.
- The menu bar dot and the sheet over the live window were seen only in render tests, not in a
  running app with a live run.
- Ubuntu's background request to entropy.ubuntu.com raises a request at each start. This is a
  defect, to be fixed.

## 58. Next version, stages E, R and the C9 scenarios on real VMs (12 December 2026)

Run by the managing session under `scripts/timed.sh 45`, on a quiet Mac (load under 6), after
the base image was rebuilt with the new template. Nothing here needs a step from you.

| Scenario | Result | Checks |
| --- | --- | --- |
| `c9-access-session` | passed | 7 of 7 (the first run failed one check under a load of 25; the run on a quiet Mac passed) |
| `r-root-once` | passed | 7 |
| `r-root-session` | passed | 6 |
| `r-root-deny` | passed | 5, after the fix below |
| `e7-mac-sync` | passed | 6 (a Mac change is in the guest after 1.7 s; a conflict keeps the guest's file; "take the Mac's" works; apply still works) |

Found and fixed on the way: `sudo true` was refused as "no such program" because the front
looked the name up as a shell word, and `true` is a builtin. The front now looks for an
executable file in the absolute PATH entries. The front's own messages tell the person to
run `sudo true`, so this was a real fault.

Also changed: the integration runner's check of the real folders now compares `~/.aviary` and
`~/Library/Application Support/Aviary` before and after a run. Before, it failed every scenario
because `~/.aviary/bin` (your shims) exists.

Not verified:
- `f5-codex-chatgpt` PASSED on 12 December 2026 (after your yes), with your ChatGPT sign-in: sign-in
  ends 0, the Codex run ends 0 and answers "ready", `POST /backend-api/codex/responses` answered
  200, no exchange with auth.openai.com succeeded, no VM disk file holds the access token. It took
  fifteen runs: Codex needed three endpoints, uncompressed bodies, a dotted placeholder, and the
  input items, tools and request fields it sends (amendment C88). The shapes of those items were
  inferred from the Codex binary, not captured from a real body; Codex updates may add more.
- `check 6` of `e7-mac-sync` does not check that `notes.txt` ends as the Mac's version after apply.
- `make lint` fails with 62 swift format errors in 20 files that this work did not touch (listed
  in `.build/test-logs/lint.log` on the managing session's disk).


## 59. New Run, containers and the ChatGPT checks (14 December 2026, for 0.3.0)

What to test by hand:

1. New Run: in the Runs page press "+" (or File > New Run…, ⌘N). Choose a folder, the agent,
   the model. Open "More", set Network to "Allow list" and add one host. Press Start. Expected:
   the run's page opens on its Terminal tab. Open New Run again on the same folder: your last
   choices are filled in.
2. Containers: in a new run's terminal type `docker compose up -d` with a `compose.yaml` of two
   services (for example nginx and redis). Expected: the run's Containers tab lists both as
   running; a click on one shows its log; Stop, Restart and Remove work (Remove asks first).
3. Cache: start a second run and pull the same image. Expected: it is fast, and Images >
   Container images lists the image with its size.
4. CLI: `aviary containers <run>` and `aviary containers logs <run> <name>`.
5. Codex with your ChatGPT sign-in still answers.

Verified by scenarios: `k-containers` passed (Compose up, the list on the Mac, the logs, the
second pull made no Docker Hub blob request, deleting a run keeps the cache), `f5-codex-chatgpt`
passed with the stricter checks.

Not verified: the New Run sheet in the running app (only render images), the Containers tab and
the Images tabs in the running app, the cache with Docker Hub hosts other than the two pinned
download hosts, a VM image without network Open.

## 60. Direct mount and the request panel (15 December 2026, for 0.3.0)

1. In a terminal, in a test project with git: `aviary run --fs direct`. Expected: one line says
   the agent writes the folder directly and that this stops mistakes, not an agent that tries to
   get around it; the run starts in the project folder itself.
2. Ask the agent to create a file and commit it. Expected: the file and the commit are in your
   folder at once (`git log` on the Mac shows it). Edit a file on the Mac while the run goes on;
   the agent sees the change.
3. Ask the agent to change `.vscode/tasks.json` (or `.git/hooks/pre-commit`). Expected: the
   write fails; the agent runs `aviary-request path ...`; a panel opens under the Aviary icon
   (without taking the keyboard from the terminal) and a notification comes, both with the run,
   the agent, the project path, the path and the reason. Answer This session: the write works.
   A request for `.git/hooks` or `.claude` can never be stored for the project.
4. End the run. Expected: the run's notes list the changed files and flag the risky ones
   "Can run on your Mac".
5. In the app: New Run with Files set to Direct on a new folder. Expected: the confirmation once;
   the second run of the same folder does not ask.
6. Try `aviary run --fs direct` in your home folder or in `~/.ssh`. Expected: refused.

Verified by scenario `w-direct` in a VM: edits both ways, the commit, protected writes and
renames refused, isolation, the run-end list, the project kept. Known gap (amendment C90, way
B): another spelling of a protected name (`.GIT/config`) reaches the real file; the run-end
list flags it.

Not verified: the panel, the notification and the confirmation in the running app (render
images only); the daemon opening the app in the background.

## 61. Claude Desktop in Aviary (group D, 18 December 2026)

1. Settings, Claude Desktop: turn on "Use Aviary from Claude Desktop". Expected: the sheet says
   what changes and that there is no undo; after Turn on, Status On.
2. Check the folder list under "Folders the agent can use". Expected: your visible home folders,
   without Library, bin, Applications and dot folders.
3. In Claude Desktop: Code tab, New session, Runs on, Add SSH connection, host `aviary`. Pick a
   folder under one of those roots (for example a project in ~/Sites) and start a session.
   Expected: the first connection takes up to a minute (the VM starts); Aviary's run list shows
   "Claude Desktop".
4. Ask it to create a file. Expected: the Aviary panel asks "Claude Desktop wants to change files
   in <folder>" with Deny, This session and Always. Answer This session: the file is in the real
   folder on the Mac and `git status` sees it. Ask it to write in another home folder: refused
   (read-only).
4a. Start a new session in another folder and answer Always. Expected: the folder is listed in
   Settings under "Folders Claude Desktop can always change"; after the Desktop run ends and
   starts again, no question is asked for it. Remove it there: read-only again at the next run.
5. Ask it to write `.git/config` or `.claude/settings.json` of that repo. Expected: refused
   (read-only).
6. Leave it idle for two minutes, then send a new message. Expected: it answers (the run wakes).
7. Stop the Desktop run in Settings. Expected: the run-end list shows what changed, marked "no
   undo".
8. Turn the switch off. Expected: the Aviary lines are gone from ~/.ssh/config.
Not verified by the managing session: steps 1 to 8 with the real Claude Desktop (the scenario
`d-desktop-ssh` covers the SSH path with `ssh` and `sftp`).
