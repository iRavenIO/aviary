# Spike 2 finding: the file door

Run on 1 December 2026 by the managing session, from `spikes/s2-filedoor/` (brief:
`docs/briefs/spike-2-file-door.md`). Result: **the share works as spec section 9 assumes.** The
guest mounts it at the project's own path, and the `agent` user reads, writes and runs `git`
there. Nothing in the base image has to change.

## What was run

- Mac: 8 CPUs. The 1-minute load was 7.4 before the measure boot and 9.4 after it; the owner's
  own programs were running. Every time below was measured under that load.
- VM: 2 CPUs, 4 GB, root disk `cached` and `fsync`, balloon on (amendment B14).
- Guest: Ubuntu 24.04.5, Node.js 18.19.1, npm 9.2.0, git 2.43.0 from Ubuntu's archive.
- Test project: `eslint/eslint` at `v9.30.0`, 2,392 tracked files, 35 MB; its `node_modules` is
  361 MB in 36,807 files.
- Boots: one base boot, three prepare boots (two failed on the lockfile, see Surprises), two
  measure boots (the second after the fixes). No boot showed a corrupt guest: 40 checksum checks
  of 1,219 system files in the last boot, all good, no kernel error.
- Three runs per timed test; five per edit case.

## Timings

| Test | On the share | 9.4 layout (`node_modules` on the VM's disk) | All on the VM's disk |
|---|---|---|---|
| `npm ci --offline`, median (range) | 13.5 s (12.5 to 17.3) | 8.2 s (8.2 to 9.4) | 7.6 s (6.8 to 7.8) |
| `git status`, cold | 0.68 s (0.56 to 0.68) | | 0.031 s |
| `git status`, warm | 0.096 s (0.091 to 0.106) | | 0.009 s |

The layout of spec 9.4 costs 7% over the VM's own disk for `npm ci`; without it the cost is 77%.
`git status` on the share is 10 to 20 times slower than on the VM's disk, and still under a
second.

Clones on the Mac (warm page cache):

| Method | Project without `node_modules` | Project with `node_modules` (39,215 files, 383 MB) |
|---|---|---|
| One `clonefile(2)` of the folder | 0.03 s | 0.63 to 0.86 s |
| `cp -c -R` | 0.45 to 0.51 s | 8.4 to 8.8 s |
| Walk that clones file by file and skips the VM-local names (B13) | 0.34 to 0.39 s | 0.36 to 0.37 s |

The B13 walk does not depend on the size of `node_modules`.

Edit visibility:

| Direction | Result |
|---|---|
| Mac writes in place, guest reads the new content | 1.4 to 5.5 ms on the guest's clock (includes the console delay) |
| Mac replaces by rename, guest reads the new content | about 1.0 s in the first boot (five of five); 0.39 s and 0.01 s in the first two runs of the second boot. The guest keeps a name's old file for up to a second |
| Guest writes and closes, Mac reads the new content | within about 0.1 s of the close (the clocks are lined up only to about 0.1 s); FSEvents reports it 10 to 13 ms later |

## Checks

| # | Check | Result |
|---|---|---|
| 1 | Ownership and modes | The guest shows every file that came with the project as `root:root` with the Mac's modes. `agent` can still append to such a file, replace it by rename, delete it and create files beside it. A file `agent` creates or changes shows as `1000:1000` afterwards. On the Mac every file is the Mac user's (uid 502, gid 20), whoever wrote it in the guest. So the guest's user makes no difference to what the share allows, as spec 9.13 says |
| 2 | Symlinks | A link to an absolute Mac path that exists only on the Mac is dangling in the guest. A link to `/etc/os-release` reads the guest's file. `npm ci` made 71 links under `node_modules/.bin` on the share and they run |
| 3 | Hard links | Allowed in the guest inside the share; both names show link count 2 and one inode |
| 4 | Case | `Readme` and `README` are one file: the Mac's volume ignores case, and the guest sees that. An exclusive create of the second name fails |
| 5 | inotify | Fires for the guest's own writes. Does not fire for an edit made on the Mac, in place or by rename |
| 6 | Locks and mapped files | `flock`, `fcntl` locks and a write through `mmap` work |

## Surprises

1. **The B13 walk removes tracked files.** The test project keeps test fixtures in folders named
   `node_modules` (17 folders). The walk skips them at any depth, so `git status` in a fresh
   workspace lists them as deleted (61 lines). Spec 9.4 covers such folders with empty ones only
   up to three levels deep and "wherever they exist", so the outcome in the guest is the same
   there; deeper ones would be present under spec 9.4 and are missing under B13. M4 must never
   read a missing file under a VM-local name as a deletion to apply. The run banner already says
   that dependency folders start empty.
2. **A rename on the Mac can stay unseen for a second.** No use in M2 depends on it; the record
   of file changes (M5) reads the Mac side.
3. **No change notice in the guest for Mac-side edits.** A watcher in the guest (a dev server)
   will not see files the user edits on the Mac during a run. In Isolated workspace the user
   does not edit the workspace, so this matters for Direct mount only (deferred).
4. **File names differing only in case collide**, as on the Mac itself. A project that needs
   both names cannot be cloned to this Mac in the first place.
5. The prepare boot failed twice before it made a lockfile: the project depends on two of its
   own folders by `file:` and its `.npmrc` sets `install-links=false` and `package-lock=false`.
   This is a fault of the spike's scripts, fixed there; it says nothing about the product.
6. The cache of spike 1 and of M1 under `~/Library/Caches` was gone on 1 December (the Mac
   empties that folder when it wants space). The Ubuntu image was downloaded again, 592 MB, with
   the signature check. Anything under `~/Library/Caches` must be treated as a cache.

## What was not run

- A quiet Mac. The numbers are comparisons under one load, not budgets.
- Node.js 22 (the base image's version); Ubuntu's archive has 18.
- A project above a few thousand files, and the 2 GB case of spec 17.11.
- Mounts inside the project folder and firmlinks (FS-9).
- The guest as `root` (the checks ran as `agent`, the setup as root).

## What it means for the specification and the plan

- Spec 9.13 ("the guest user doesn't matter") holds, and more strongly than the guest's own
  file modes suggest: ownership shown in the guest is not a control.
- Spec 9.4 and amendment B13 stand. Surprise 1 is recorded for M4.
- M2 task 12 needs no ownership step and no change to the `agent` user.

## Left on the Mac

`~/Library/Caches/aviary-spikes/s2` (4.7 GB: two base disks, the test project, run logs) and the
Ubuntu image under `~/Library/Caches/aviary-m1/downloads` (592 MB). Remove the first with
`rm -rf ~/Library/Caches/aviary-spikes/s2`.
