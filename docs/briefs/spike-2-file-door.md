# Brief: spike 2, the file door

Written 14 November 2026 by the managing session. For the development agent. Status: **not approved to start**; the owner gives the go-ahead.

## Question

With a virtio-fs share mounted at the project's own absolute path in the guest, how fast are `npm install` and `git status` on a real project, on the share and on the VM's local disk? How long does it take to clone a project folder on the Mac? Does the guest see edits made on the Mac promptly, and does the Mac see the guest's?

Isolated workspace (ADR 0006) and the host-observed record of file changes rest on these answers. The numbers are written down; the owner judges them. There is no threshold to pass.

## Read first, in full

From the specification: 8.2 (the share and root disk rows), 8.3 step 6 (the `agent` user), section 9 from its start through 9.4, 9.13, and 14.5 steps 1 and 2 (how the guest mounts the share). 17.3 cases FS-1 to FS-10 for context only.

From this repository: ADR 0006 (the Filesystem and Guest user rows), amendments B14 to B18 (what spike 1 changed), amendment B13 (workspace build and the clone walk), and the spike 1 finding `docs/spikes/s1-network-door.md`, mainly its surprises. Amendments A5, A8 and B9 for context only; the spike implements none of them.

## What to build

Throwaway code under `spikes/s2-filedoor/`.

1. Copy the spike 1 launcher into `spikes/s2-filedoor/launcher/` and add one `VZVirtioFileSystemDeviceConfiguration` with tag `share` over a `VZSingleDirectoryShare`, read-write. Keep the network device on the spike 1 netstack. Do not edit `spikes/s1-netdoor/`; use its netstack binary as it is, or copy its source.
2. A prepare boot that makes a new base disk from `~/Library/Caches/aviary-spikes/s1/base-hvc0.raw` (kernel console on `hvc0`, getty masked; no new image download). It installs `nodejs`, `npm` and `git` from Ubuntu's archive through the netstack, creates user `agent` (uid 1000, no sudo) as spec 8.3 step 6 does, and fills `agent`'s npm cache from the test project's lockfile. The cloud image's default user may already hold uid 1000; remove it in this boot.
3. A host folder laid out as spec 9.2 and 14.5 expect: the test project, a workspace cloned from it, and the share folder that holds the workspace. The guest mounts the share at `/mnt/share` and bind-mounts the workspace onto the project's absolute path on the Mac.
4. One measurement boot that runs every timed test and every check below, as `agent`, and prints results to the console with a fixed prefix, as spike 1 did.

Timed tests, at least three runs each, median and range recorded:

- `npm ci --offline` from the filled cache, in three layouts: (a) all on the share; (b) project on the share with `node_modules` bind-mounted from the VM's disk, as spec 9.4 does; (c) all on the VM's disk.
- `git status`, cold (guest page cache dropped as root) and warm, on the share and on the VM's disk.
- On the Mac: one `clonefile(2)` of the project folder, and a walk that clones file by file and skips the VM-local folder names (B13). Each with and without a `node_modules` folder in the source.
- Edit visibility: the Mac writes a file in place and by rename over it; time until the guest reads the new content. The guest writes; time until the Mac reads it and until FSEvents reports it.

Checks, each with a recorded result and the output:

1. Ownership and modes: who owns the project's files as the guest sees them, whether `agent` can create, chmod +x, rename and delete, and what owner and mode the files the guest creates get on the Mac.
2. Symlinks: a link in the project to an absolute Mac path resolves to the guest's own path (spec 9.13); `npm ci` can create the links under `node_modules/.bin`.
3. Hard links made in the guest: allowed or refused, and how the Mac sees them.
4. Case: creating `Readme` and `README` in one folder from the guest.
5. Change notification: does inotify in the guest fire for an edit made on the Mac?
6. Locks and mapped files: `flock`, an `fcntl` lock, and a write through `mmap` on the share (python3 is in the image).

Notes, to save time:

- Root disk: `cachingMode .cached`, `synchronizationMode .fsync`, balloon on (amendment B14). Spike 1 lost two runs to a corrupt guest with the defaults of spec 8.2. Print the settings in every run's log.
- Guest health: in every boot, keep the loop of spike 1 that compares checksums of system files every few seconds, and print kernel messages to the console. A mismatch, an "Illegal instruction" or a kernel Oops under these settings is a result of its own: stop and report it.
- Fill the npm cache in the prepare boot so the timed runs measure files, not the network.
- The launcher's console marker can tell the Mac when to edit and when to look; its timestamps give the host side of each delay.
- The Mac's page cache cannot be dropped without sudo. Say which Mac-side figures are warm.
- Ubuntu's archive has Node.js 18, not the 22 of spec 8.3. Record the versions used.

## Limits

- Downloads: the Ubuntu packages above and the test project's npm dependencies, in the prepare boot, and the test project itself. Each needs the owner's yes. Before each one, say how much it will download and how much disk it will use.
- Test project: a real open-source JavaScript project of moderate size, cloned on the Mac into the spike's cache folder, never into the repository. Proposed: `eslint/eslint` at a release tag, shallow clone, a few thousand tracked files, a checkout under 100 MB and a `node_modules` of a few hundred MB (rough; **to be confirmed by the owner**). If it has no lockfile, make one once in the prepare boot and use it for every run. Never use one of the owner's own project folders.
- Disk: do not start with less than 10 GB free on the Mac. Stop the VM and the spike if free disk falls below 6 GB at any point; check it in the launcher's heartbeat.
- Load: read the load average before each boot and record it. Do not boot when the Mac is saturated; spike 1 showed a saturated Mac stalls the guest.
- One VM at a time, 2 CPUs, 4 GB. No Docker, nothing that needs sudo, no real credential.
- No Direct mount, warm VMs, macOS guest or share swap (ADR 0006). No workspace engine, exclusions or `.git/config` cleaning beyond what the layout needs.
- When finished, stop the VM and list the files left outside the repository, with sizes.

## Passes when

1. The guest mounts the share at the project's absolute path, and `agent` reads, writes and runs `git` there. If not, stop and report.
2. The timed tests above are measured and written down, with the run count, median and range.
3. Each of the six checks has a recorded result: works, fails, or behaves differently, with the output.
4. No boot showed a corrupt guest, or the ones that did are reported with their logs.
5. Recorded with the numbers: disk settings, Node.js, npm and git versions, project name and tag, free disk and load average before and after each boot.

## What to deliver

- The code under `spikes/s2-filedoor/` with a short README on how to run it.
- A finding in `docs/spikes/s2-file-door.md`: the measured tables, what was run and what was not, every surprise, and anything in spec section 9, 8.2, 14.5 or the amendments that the spike shows to be wrong.
- If the share cannot be used as section 9 assumes: stop and report; do not redesign.
