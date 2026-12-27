# Installer notes

For somebody who writes an installer or an updater for Aviary, or packs a build of their own. Aviary has
neither today: a release is a disk image, and [update-and-remove.md](update-and-remove.md) has the steps by hand.

Tried on Macs with Apple silicon and macOS 27. The section "Not tried" lists the rest.

## Which Macs

- macOS 26 or later (`Package.swift`, `project.yml`) and Apple silicon. There is no Intel build of the helpers and
  no Intel image of the guest. Refuse any other Mac with a plain sentence.
- The first base image needs about 13 GB of free disk and a network connection. A build is refused below the size
  of the image plus 5 GB, a run below 5 GB.
- The image store clones files, so the data folder must lie on APFS.

## The bundle

```
Aviary.app/Contents/
  MacOS/Aviary             the app
  MacOS/aviaryd            the background service
  Helpers/aviary           the command line tool
  Helpers/av-*, avx-*      the network helpers, the diff helper, the image builder
  Resources/               agents, rules, sandbox profiles, templates of the image build
```

- Keep this layout. `aviaryd` finds the helpers and resources through `--app-contents`.
- Copy files, never link them. The sandbox works on real paths, and a helper is refused a file behind a link that
  leads out of the bundle.

## Signing

- Sign from the inside out: the helpers first, the app last, each with its own entitlements file from
  [`packaging/`](../packaging/README.md) and the hardened runtime.
- `aviaryd` needs the virtualization entitlement.
- The app and the daemon check each other's signature. A program signed by a team accepts only programs of the
  same team and the same user; a program without a team accepts any program of the same user.
- `make release` signs, notarizes and staples. It packs the Debug configuration.
- macOS ties a Keychain item to the signature of the program that wrote it. With an ad hoc signature every new
  build is another program, so macOS can ask again for access after an update.

## The background service

- The app registers `aviaryd serve` with `launchctl bootstrap gui/<uid>` when it opens and removes it when it quits.
  Nothing is written to `~/Library/LaunchAgents`, and nothing needs `sudo`.
- After a crash of the app the job stays loaded until the next start or logout.
- A build of the Release configuration uses `SMAppService` and the launchd job inside the bundle. That way is
  written and tested with a stand-in only.
- To replace the app, quit it and wait until the service has ended. It waits up to 30 seconds for a build that runs,
  but launchd ends it after 20.

## Files outside the bundle

| What | Where |
|---|---|
| Settings and the command | `~/.aviary-preview` |
| Runs, images, logs | `~/Library/Application Support/Aviary Preview` |
| Links for the terminal, the connection for Claude Desktop | `~/.aviary/bin`, `~/.aviary/ssh` |
| Keys and sign-ins | The login keychain, services that start with `com.iraven.aviary.` |

- Create none of them. The app makes its folders at the first start, with mode 0700.
- Never delete them without asking: they hold the person's work. The saved memory of an agent is in
  `projects/<project>/agent-state/<agent>/` of the data folder.
- Finished images carry the flag `uchg`, so `rm -rf` fails. Clear it first with `chflags -R nouchg`.
- Do not edit shell files without asking. A link `~/.local/bin/aviary` needs no `sudo`, but that folder is not on the
  `PATH` of a new Mac.
- Replace a link or an app only when it is Aviary's own.

## The network

- All traffic of a build and a run goes through Aviary's gateway in user space. Aviary has no packet filter, no VPN
  profile and no system extension, so macOS asks for no permission.
- The gateway answers HTTPS with a certificate authority of its own that lives for one build or run.

## The sandbox of the helpers

- The helpers start through `sandbox-exec` with a profile from `Contents/Resources/sandbox`. The profiles take their
  paths as parameters, so the app can lie in any folder.
- Apple marks `sandbox-exec` as deprecated. If a later macOS removes it, the helpers do not start.
- `tests/security/sandbox-*.sh` check the profiles.

## Not tried

- A Mac with 8 GB of memory, or another virtual machine tool that runs at the same time.
- A company proxy, a VPN, or a firewall that inspects TLS.
- A home folder with a space in its name, on another disk or on a network share.
- Project folders whose files iCloud has not downloaded.
