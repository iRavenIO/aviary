# Installer notes: what Aviary needs to work on every Mac

Written on 2 December 2026, after the preview app (M6 part a). The installer itself is
milestone M11 (roadmap section 3.8) and is not built. This file collects what the person who
writes it must know, so that nothing learned so far is lost.

Each point carries one of three marks:

- **Tested**: tried on the development Mac (macOS 27.2.1, Apple silicon).
- **From the code**: the repository states it, but nobody tried it on another Mac.
- **Unknown**: must be found out before the installer ships.

Aviary has run on one Mac only. Every claim about "every Mac" below is a requirement to
meet and test, not a result.

## 1. Which Macs can run Aviary

| Point | State | Source |
|---|---|---|
| macOS 15.0 or later | From the code | `Package.swift` (`.macOS(.v15)`), `project.yml` (`MACOSX_DEPLOYMENT_TARGET: "15.0"`) |
| macOS 27.2.1 works | Tested | The real runs of M2a and the preview trial |
| macOS 15 and 26 work | Unknown | Never run there |
| Apple silicon only | From the code | The `Makefile` builds every helper for `darwin/arm64` and the guest for `linux/arm64`; the base image is Ubuntu arm64 |
| Intel Macs | Not supported | No x86 build of the helpers, no x86 guest image |

What the installer must do:

1. Refuse an Intel Mac and a macOS older than 15.0 with a plain sentence that names the
   requirement. Set `LSMinimumSystemVersion` and `LSArchitecturePriority` (arm64 only) in
   `Info.plist` so Finder refuses too.
2. Before M11 ends, run the owner test plan on the oldest supported macOS (15.0) and on the
   newest. The Virtualization framework changed between releases; code that works on 27 may
   use an API that 15 lacks. Build with the deployment target, and also run there.
3. If Intel support is ever wanted, it is a separate project: x86 helpers, an x86 base
   image, and a second pass of every boot test. Do not promise it in the installer.

## 2. Signing: the reason the preview cannot be handed out as it is

| Point | State |
|---|---|
| `aviaryd` needs the entitlement `com.apple.security.virtualization` (`packaging/aviaryd.entitlements`) | Tested |
| The preview is a Debug build with an ad hoc signature (`codesign --sign -`) | Tested |
| An unsigned Release build refuses XPC connections, by design | From the code |
| A build signed with a Developer ID and notarized | Done for the disk image on 7 December 2026 (`scripts/notarize-package.sh` takes a .dmg) |

What the installer must do:

1. Sign with a Developer ID Application certificate: the app, `aviaryd`, and each helper in
   `Contents/Helpers`, each with its own entitlements file from `packaging/`, with the
   hardened runtime (`--options runtime`), inside out (helpers first, the app last).
2. Notarize the disk image and staple the ticket. An ad hoc build copied to another Mac is
   stopped by Gatekeeper, and its virtualization entitlement is not honoured the same way.
3. Check that the XPC peer check (which compares the caller's signature to ours) passes with
   the real team identifier. It has only ever run in its Debug form.
4. This needs the owner: a Developer ID, and the decision to publish (project rules: handing
   the app to anyone but the owner is a release).

## 3. The background service

| Point | State |
|---|---|
| The preview registers `aviaryd serve` with `launchctl bootstrap gui/<uid>` from a plist in its own root, and boots it out at quit | Tested |
| The label is `com.iraven.aviary.preview.<8 hex of the root>` | Tested |
| The release registers the service with `SMAppService` (milestone M2b) | From the code: the wrapper (`apps/Aviary/Core/Sources/LoginService.swift`) and the plist with `ProgramArguments` are built and tested with a fake. A real registration has never run; it needs a signed build |

What the installer must do:

1. Use `SMAppService` with a plist inside the bundle (`Contents/Library/LaunchAgents`). The
   user then sees Aviary under Login Items and can switch it off there. Handle the "requires
   approval" state with a sentence that sends the user to System Settings.
2. Never write to `~/Library/LaunchAgents` and never need `sudo`. Aviary needs no root
   helper and no system extension today; keep it so.
3. The paths in the service's arguments must follow the app if the user moves it. The
   preview writes absolute paths at each launch; `SMAppService` uses bundle-relative paths.
4. App Translocation: an app started from the disk image or from Downloads runs from a
   random read-only path. Detect it and ask the user to move the app to Applications before
   registering anything. Unknown how the current code behaves there.

## 4. Bundle layout

Tested on the Debug build:

```
Aviary.app/Contents/
  MacOS/Aviary            the app
  MacOS/aviaryd           the background service
  Helpers/aviary          the command line tool
  Helpers/av-netstack     the network helper
  Helpers/avx-imagebuilder the image builder
  Resources/              assets
```

`aviaryd` finds the helpers through `--app-contents`. The installer must keep this layout,
and the guest binary and other resources the base build reads must be inside the bundle, not
in the build folder. From the code; a clean Mac without the repository was never tried.

## 5. Folders

| Folder | Used by | State |
|---|---|---|
| `~/.aviary` | Release: configuration | From the code |
| `~/Library/Application Support/Aviary` | Release: images, runs, state | From the code |
| `~/.aviary-preview`, `~/Library/Application Support/Aviary Preview` | Preview only | From the code (the trial used a folder under `~/Library/Caches`) |

What the installer must do:

1. Create nothing at install time. The app creates its folders at first launch, mode 0700.
2. Paths with spaces and non-ASCII characters in the home folder: the wrapper and the plist
   are quoted (reviewed), but the Dashboard's displayed command is not (open point L3 in the
   handover). Test with a user whose home folder has a space.
3. A home folder on a case-sensitive volume, on an external disk or on a network share:
   unknown. The disk image store needs APFS (clones); check the volume type and refuse
   others with a sentence.
4. FileVault and iCloud "Desktop and Documents": project folders there are shared into the
   VM; unknown whether files that are not downloaded yet behave.

## 6. The `aviary` command

Tested: the preview writes a wrapper at `<root>/bin/aviary` and shows the full path; it does
not touch `PATH`.

What the installer must do: offer to add the command, show exactly what will change, and do
it only on a yes. Do not edit shell files silently. A symlink in `/usr/local/bin` needs
`sudo` on a clean Mac (the folder may not exist), so prefer a line the user adds to their
own shell file, or `~/.local/bin`.

Tried on 2 December 2026 (`scripts/install-preview.sh`): a link `~/.local/bin/aviary` to the
wrapper needs no `sudo`. The folder is not on the PATH of a clean Mac, so the installer must
say so and show the line to add. The script replaces a link or an app only when it is its
own: a link that points elsewhere, or an app with another bundle identifier, is left alone.
The installer needs the same rule.

## 7. Disk, memory and network

| Point | State |
|---|---|
| First base build downloads 592 MB | Tested |
| First base build needs at least 13 GB free | From the code |
| A build is refused below the image's target size plus 5 GB; a run below 5 GB (ADR 0007) | From the code |
| Base build took 187 s on the development Mac | Tested |
| Memory needed per run, and behaviour on an 8 GB Mac | Unknown |
| Behaviour behind a company proxy, a VPN, or a TLS-inspecting firewall | Unknown |
| Behaviour when another VM tool (Docker Desktop, UTM, Parallels) runs at the same time | Unknown |
| A run's folder is mostly APFS clones of the project; `du` and Finder count them in full, the app shows private bytes (a lower bound) | Tested on the development Mac |
| A run whose Changes are decided loses its working copy and keeps only the files it changed | From the tests |
| An idle run's VM pauses after 60 s (frees CPU, not memory) | From the tests |

What the installer must do:

1. Show the disk need before the first build, not after it fails.
2. Decide and state a minimum memory size after measuring one run and two runs at once.
3. The first build needs the network (Ubuntu's image server and the agent's download). Say
   so, and make a failed download resumable or cleanly repeatable. Nothing is downloaded at
   install time.
4. macOS shows no permission prompt for our network path today (our own netstack, no packet
   filter, no VPN profile). If that changes, the installer text must change with it.
5. Every build and run reaches the network through Aviary's own gateway. The gateway answers
   HTTPS with a CA of its own that lives for one build or run. A base build therefore
   downloads Node.js and the agent only after the guest has that CA (M3 plan ruling G25). A
   Mac behind a firewall that inspects TLS adds a second CA in front of ours; the helpers
   then check the upstream with the system's trust store. Unknown whether that works.
6. macOS fact, tested on 27.2.1: a socket handed to another process over a Unix socket is
   lost if the sender closes its end before the receiver has taken it. The helpers keep the
   sent end open until the receiver confirms it (M3 plan ruling G24). Test the gateway on the
   oldest supported macOS; this behaviour is not documented by Apple.

## 8. Update and uninstall

Unknown, not designed:

- Update: how a new version replaces the app while the service runs (quit, boot out,
  replace, register again), and what happens to images built by the old version (the image
  format and the guest protocol both carry a version number).
- Uninstall: unregister the service, remove the two folders (only on the user's word, since
  they hold their work), remove the `PATH` line if we added it. A user who drags the app to
  the Trash leaves the service registration behind; `SMAppService` cleans that up, the
  preview's `launchctl` job does not (it ends at the next logout).
- Sealed images: the image store sets the `uchg` flag on every finished image (tested). A
  plain `rm -rf` of the data folder fails with "Operation not permitted". The uninstaller
  must clear the flag first (`chflags -R nouchg`), and the text for a user who deletes the
  folder by hand must say so.
- Saved agent state (from the code, run on one Mac): the daemon keeps the agent's own files
  between runs in the data folder, `projects/<project-id>/agent-state/<agent-id>/state.bin`
  (mode 0600, up to 256 MiB per project and agent). A state that could not be restored is set
  aside beside it as `state.bad`. This is the user's work: an update must keep both files, and
  the uninstall text must name them. The format carries a version number; a new version of
  Aviary that cannot read an old state sets it aside and starts without it.
- A build that is running when the service stops is cancelled; the service waits up to 30
  seconds for it (from the code). An updater that replaces the app must wait for the service to
  end and not kill it sooner.
- A crash of the preview leaves its job loaded until the next launch or logout (tested, see
  test plan 5.3). The release must not have this gap.

## 9. Sandbox profiles of the helpers

The network helpers and the image builder start through `sandbox-exec -f` with a profile from
`Contents/Resources/sandbox` (ruling G10 of the M3 plan). Found on macOS 27.2.1, the only
version tried so far:

- A profile needs read access to the program file itself and to `/`, or the helper does not
  start. The profiles take the paths as parameters (`HELPER_DIR`, `RULES_DIR`, `WORK_DIR`,
  `INPUTS_DIR`, `OUTPUT_DIR`), so they hold no absolute path and work wherever the app is
  installed.
- `av-injector` and the image builder must be able to list their own folder, or the system's
  certificate check fails. They also need the resolver socket and the trust daemon.
- The sandbox does not check the creation of a socket. It checks connect, bind and listen.
- A violation is logged without the remote address, only the port.
- The image builder needs `TMPDIR` inside its work folder, and its output folder must exist
  before it starts.
- The image builder reads its inputs from `Contents/Resources` (`INPUTS_DIR`) and its profile
  from `Contents/Resources/sandbox`. The sandbox works on real paths, so these must be real
  files inside the bundle. A bundle whose resources are symbolic links to another folder does
  not work: the helper is refused its inputs. The installer must copy, never link.
- `sandbox-exec` is marked deprecated by Apple but ships with the system. If a later macOS
  removes it or changes the profile language, the helpers will not start.

Before the installer ships: run `tests/security/sandbox-*.sh` on the oldest and the newest
supported macOS, and from an install path with a space and a non-ASCII letter.

## 10. Credentials in the Keychain

Built in M3. The Keychain code has run against a fake only; no real item has been written yet.

- Each credential slot is one generic password in the user's login Keychain, service
  `com.iraven.aviary.credential.<slot>`, never synchronised to iCloud.
- The Keychain is one per user, and a data folder is one per root. A daemon on any root but
  the real `~/.aviary` uses the prefix `com.iraven.aviary.credential.root-<...>.`, so a Debug
  or test daemon cannot see or change a slot of the installed app.
- macOS ties an item of the login Keychain to the signature of the program that wrote it. With
  ad-hoc signing every new build is another program, so an update can make macOS ask the user
  to allow access again, or refuse silently. A Developer ID signature that stays the same
  across versions avoids this. Test it with two versions before the installer ships.
- The uninstaller must name these items: removing the app and the data folder leaves them.
  `aviary credential remove <slot>` deletes one.

## 11. Test list before the installer ships

Run each on a Mac that never had the repository or Xcode:

1. Oldest supported macOS on Apple silicon: install, first build, a run, quit, uninstall.
2. Newest macOS: the same.
3. A standard (non-admin) user account.
4. A home folder with a space and a non-ASCII letter.
5. The app started from the disk image without copying it first.
6. The app moved to another folder after first launch.
7. Two user accounts on the same Mac, one after the other.
8. Low disk (under 13 GB) and no network at first build.
9. Logout, restart, and sleep during a run.
10. An Intel Mac and macOS 14: the refusal sentence appears.
11. The sandbox tests of section 9 on each macOS version above.
12. A credential set with one version of the app and read after an update to the next.

Record each result in `docs/owner-test-plan.md`.
