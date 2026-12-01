# Spike 2: the file door

Throwaway code for the question in `docs/briefs/spike-2-file-door.md`. None of it is meant for the product. The result will be in `docs/spikes/s2-file-door.md`.

## Parts

| Path | What it is |
|---|---|
| `launcher/main.swift` | The spike 1 launcher plus one virtio-fs device (tag `share`, `VZSingleDirectoryShare`, read-write) for `--share`, root disk defaults of amendment B14 (`cached`, `fsync`, balloon on), the console markers below, and a heartbeat every 10 s that logs the Mac's free disk and load average and stops the VM when free disk falls below `--min-free-gb` (default 6). |
| `netstack/` | Spike 1's netstack source, copied unchanged (only the module path differs). DHCP, DNS forwarded to the Mac's resolver, outbound TCP and UDP. |
| `tools/clone.swift` | `s2-clone`: Mac-side clone timings. `whole` is one `clonefile(2)` call on a folder; `walk` clones file by file and skips the VM-local folder names of spec 9.4 at any depth (amendment B13); `time` times any command. |
| `guest/s2-prepare.sh` | The prepare boot (below). |
| `guest/s2-measure.sh` | The measurement boot (below). |
| `guest/s2-edit.py` | Called by `s2-measure.sh` as `agent`: edit visibility timings, inotify (check 5), locks and `mmap` (check 6). |
| `guest/s2-health.sh` | Spike 1's health loop, in every boot: checksums of 1,000+ system files every `S2_HEALTH_INTERVAL` seconds (default 5), and kernel messages that look like errors. It runs during the timings too, so it adds some load in the guest. |
| `lib.sh` | Paths and the start checks shared by the scripts. |
| `build.sh` | Builds everything into `build/` (ignored by git) and signs the launcher ad hoc with `com.apple.security.virtualization`. Uses only the Go module cache (`GOPROXY=off`). |
| `run.sh` | One boot: `base`, `prepare` or `measure`. |
| `host-prepare.sh` | Mac-side steps: `fetch` (clone the test project) and `clone-times` (the Mac-side clone timings). |

## Order

Each step that downloads or boots needs the owner's yes.

1. `./build.sh` (no network).
2. `./host-prepare.sh fetch`: shallow clone of `eslint/eslint` at `S2_PROJECT_TAG` (default `v9.30.0`, to be confirmed) into `~/Library/Caches/aviary-spikes/s2/project/eslint`. Downloads the one commit; expected tens of MB. Prints the size, file counts, whether there is a lockfile, and the setting names in `.npmrc`.
3. `./run.sh base`: only when `$S2_CACHE/base-hvc0.raw` is missing. Converts the Ubuntu 24.04 arm64 qcow2 that M1 downloaded (`~/Library/Caches/aviary-m1/downloads/`, 592 MB; `S2_QCOW2` names another file) to an 8 GiB RAW disk with `.build/go/avx-imagebuilder convert` (`make build-go` first), then boots it once without a download to put the kernel console on `hvc0` and mask the login prompt there, as spike 1's prepare did. Keeps the disk as `base-hvc0.raw` only when the guest prints `S2 BASE-PREPARED`. If the qcow2 is missing, `run.sh base` prints the `avx-imagebuilder fetch` command (downloads 592 MB, signature-checked). Disk: 8 GiB sparse, about 2 GB written.
4. `./run.sh prepare`: clones `$S2_CACHE/base-hvc0.raw` (or spike 1's, if that cache still exists) and boots it with network. Downloads `nodejs`, `npm` and `git` from Ubuntu's archive (apt prints the real size in the log as `PREP-APT-SIZE`; expected under 100 MB) and the test project's npm dependencies (expected a few hundred MB). Makes a lockfile if the project has none. Keeps the result as `base-s2.raw` only when the guest prints `S2 PREPARED`. Disk: `base-s2.raw` is a clone, so it costs only what the boot wrote, expected about 1 GB.
5. `./run.sh measure`: no download. Rebuilds the share folder, clones the project into `share/workspace` with the B13 walk, adds three links for check 2 under `workspace/s2-host/`, and boots a clone of `base-s2.raw` with the share. Runs everything below and powers off. The disk clone (expected 1 to 2 GB written) is deleted afterwards; `share/nm-sample` (the `node_modules` npm made on the share, a few hundred MB) stays for step 6.
6. `./host-prepare.sh clone-times`: no network. Times each clone method three times on the project with and without a `node_modules` folder (the sample from step 5). The Mac's page cache cannot be dropped without sudo: run 1 may be partly cold, later runs are warm.

`run.sh` and `host-prepare.sh` refuse to start when free disk is below 10 GB or the 1-minute load average is above the CPU count, and print both before and after.

## What the measure boot does

As root: mounts `share` at `/mnt/share` and bind-mounts `/mnt/share/workspace` onto the project's absolute Mac path (spec 14.5 step 1); drops the page cache for the cold cases; mounts the VM-local `node_modules` for layout (b); creates one root-owned file for check 1. Everything else runs as `agent` (uid 1000, no sudo).

1. Check 1 and pass 1: owners and modes as the guest sees them; `agent` reads, creates, `chmod +x`, runs, renames and deletes; the Mac's view of new files. Then `git status` in the workspace. If `agent` cannot read and write, or `git status` fails, the boot stops here. If git refuses the folder for dubious ownership, the script says so, adds `safe.directory` for `agent` and retries.
2. `git status --porcelain`, on the share and on a copy on the VM's disk: the first run (index refresh), then `S2_RUNS` cold runs (page cache dropped before each) and `S2_RUNS` warm runs.
3. Edit visibility, `S2_EDIT_RUNS` runs each (default 5): the Mac writes in place, the Mac writes by rename, the guest writes (with and without `fsync`).
4. Checks 2 to 6.
5. `npm ci` with `S2_NPM_FLAGS` (default `--offline --ignore-scripts --no-audit --no-fund --package-lock=true`), `S2_RUNS` runs per layout: (a) all on the share, (b) project on the share with `node_modules` bind-mounted from the VM's disk, (c) all on the VM's disk. `node_modules` is removed before each run, outside the timing.
6. `S2 SUMMARY` lines: median, range and raw values for every timed label.

`--ignore-scripts` is a deviation from the brief's plain `npm ci --offline`: install scripts that download (for example a browser for tests) fail offline. `--package-lock=true` overrides a project `.npmrc` that turns lockfiles off.

## Console markers

A guest line `S2 HOST <verb> <id> <guest_ns> <args>` makes the launcher act on the share. `<guest_ns>` is the guest's `CLOCK_REALTIME`; the launcher logs a line starting `host: S2HOST id=<id> verb=<verb> guest_ns=... arrive_ns=...` with the Mac's `CLOCK_REALTIME`. Paths are relative to the share root; a path with `..`, or whose parent resolves outside the share, is refused, and the last component is never followed.

| Verb | Arguments | What the launcher does and logs |
|---|---|---|
| `sync` | none | Logs the arrival time only. The guest prints 20 of these before and after the edit timings; the smallest `arrive_ns - guest_ns` bounds the clock offset plus the console delay. |
| `write-inplace` | `PATH TOKEN` | Opens the existing file with `O_TRUNC`, writes `TOKEN` and a newline, closes; logs `done_ns` and the result. No `fsync`. |
| `write-rename` | `PATH TOKEN` | Writes `PATH.s2tmp`, then `rename(2)` over `PATH`; logs `done_ns`. |
| `hash` | `PATH` | Reads the file; logs size and SHA-256. |
| `stat` | `PATH` | `lstat`: type, uid, gid, mode, link count, inode, size, flags, symlink target; for a folder, one line per entry (first 64). |
| `watch` | `PATH SHA256` | Starts an FSEvents stream on the share root (file events, no latency) and polls the file every 1 ms until its SHA-256 matches, for up to 30 s; logs `armed_ns`, `seen_ns`, the number of reads, the first FSEvents time and flags for that path, and how many other events came. |

Edit delays from these lines: Mac to guest, `g_seen_ns - done_ns` after lining up the clocks (the guest's own `guest_ms` is an upper bound that includes the console delay); guest to Mac, `seen_ns` and `fsevent_ns` against `g_close_ns`.

## Settings

| Variable | Default | Effect |
|---|---|---|
| `S2_CACHE` | `~/Library/Caches/aviary-spikes/s2` | Everything outside the repository |
| `S2_PROJECT` | `$S2_CACHE/project/eslint` | The test project on the Mac |
| `S2_SHARE` | `$S2_CACHE/vms/s2/share` | The share root (must be inside `S2_CACHE`) |
| `S2_PROJECT_URL`, `S2_PROJECT_TAG` | `https://github.com/eslint/eslint`, `v9.30.0` | What `fetch` clones |
| `S1_CACHE` | `~/Library/Caches/aviary-spikes/s1` | Fallback place of `base-hvc0.raw`, used only if `$S2_CACHE/base-hvc0.raw` is missing |
| `M1_CACHE` | `~/Library/Caches/aviary-m1` | Where `base` looks for the qcow2 (`downloads/`) |
| `S2_QCOW2` | first `*.img` or `*.qcow2` under `$M1_CACHE/downloads` | The qcow2 `base` converts |
| `S2_IMAGEBUILDER` | `.build/go/avx-imagebuilder` | The converter |
| `S2_RUNS` | 3 | Runs per timed test |
| `S2_EDIT_RUNS` | 5 | Runs per edit visibility case |
| `S2_NPM_FLAGS` | see above | Flags for the timed `npm ci` |
| `S2_HEALTH_INTERVAL` | 5 | Seconds between health checks in the guest |
| `S2_TIMEOUT` | 900 base, 2400 prepare, 5400 measure | Seconds before the launcher stops the VM |
| `S2_DISK_CACHE`, `S2_DISK_SYNC`, `S2_BALLOON` | `cached`, `fsync`, `on` | Root disk and balloon settings |
| `S2_MIN_START_GB` | 10 | Free disk needed to start |

## Output

Each boot gets `$S2_CACHE/runs/<time>-<mode>/` with `console.log` (everything, with seconds since start), `results.txt` (the `S2`, `S2HOST` and health lines), `netstack.log`, `host-state.txt`, the seed and, for measure, `workspace-clone.txt`.

To remove everything the spike left: `rm -rf ~/Library/Caches/aviary-spikes/s2` (spike 1's cache is separate).
