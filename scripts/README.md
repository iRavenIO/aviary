# scripts

Shell scripts that build the disk image and the package, release, install on this Mac, and run
builds and tests with limits. The [Makefile](../Makefile) calls some of them.

## What is here

No script calls `sudo`. "Signs" means it needs a Developer ID identity in the login Keychain.

| Script | What it does | What it changes | Needs |
|---|---|---|---|
| `chart-check.sh` | Refuses the names of `CHART_CHECK_NAMES`, paths of the source and dead links in the chart's own repository; `chart-release.sh` calls it | Nothing | Nothing |
| `chart-release.sh` | Writes the content of the chart's own repository for a version (`chart-release.sh 1.2.3 <folder>`); tests: `test_chart_release.py` | The named folder | Nothing |
| `ci-keychain.sh` | Imports the signing certificate into a keychain of one release run, and removes it. For a runner, not for a person's Mac | The given folder, the keychain search list | The release secrets |
| `ci-release-notes.sh` | Prints the notes of one version from the changelog | Nothing | Nothing |
| `ci-swift-test.sh` | Runs the Swift tests with a time limit; names a test that hangs, with the stacks of its process | The given log file | Nothing |
| `ci-verify-dmg.sh` | Checks a released disk image and the app in it: signature, Gatekeeper, ticket, version | Nothing; mounts the image | A notarized image |
| `ci-xcodegen.sh` | Downloads the pinned XcodeGen and checks its hash | The given folder | Network |
| `clean-reinstall.sh` | Removes every installed Aviary, then calls `install-aviary.sh` | Installed app, jobs, caches, preview data, shell block; `--all`: also real data, the caches and preference files of the tests, and Aviary's Keychain items with the keys of the sealed log. Prints `sudo` commands for root's files | Signs (through the disk image step) |
| `fetch-envtest.sh` | Fetches the API server and etcd for `make test-api`, held against a pinned hash (`make envtest`) | `~/Library/Caches/aviary-m1/downloads/envtest` | Network, about 51 MB |
| `install-aviary.sh` | Builds when needed, makes the disk image and opens it | `.build/`; refuses while Aviary is installed | Signs |
| `install-preview.sh` | Copies the built Debug app into place | **Replaces `/Applications/Aviary.app`**, removes the copy in `~/Applications`, links `~/.local/bin/aviary` | A built app |
| `make-app-icon.sh` | Makes the app icon set and the menu bar icon from the drawings in `packaging/artwork` | The two icon sets in the source tree | Swift tools |
| `third-party-licences.py` | Writes `THIRD-PARTY-LICENSES.txt` after a library changes | That file | Python 3, Go, the sources of the Swift packages |
| `svg-to-png.swift` | Draws one SVG file into PNG files of the sizes asked for; `make-app-icon.sh` calls it | The files named | Swift tools |
| `make-dmg.sh` | Signs a copy of the built app and makes the disk image | `.build/installer/premium/` | `APPLE_SIGNING_IDENTITY`, Finder for the window layout, 10 GB free |
| `make-package.sh` | Signs a copy of the built app and makes an installer package | `.build/installer/premium/` | `APPLE_SIGNING_IDENTITY`, `APPLE_INSTALLER_IDENTITY` |
| `notarize-package.sh` | **Sends a package or image to Apple**, waits, staples the ticket | The given file | The Apple notary variables, network |
| `reinstall-from-package.sh` | Moves the installed app to the Trash and opens a package in Installer | **Installed app**; `--fresh` moves preview data aside | A package |
| `reinstall-preview.sh` | Quits the app, builds, installs and opens it again | **Installed app**; `--wipe-data` deletes preview data | What the build needs |
| `release.sh` | Builds at a pushed tag, makes the disk image and **notarizes it with Apple** | `.build/` | The signing and notary variables, network |
| `test-wrap.sh` | Runs a command, keeps the full log, shows failures and the last 40 lines | `.build/test-logs/` | Nothing |
| `go-tags.sh` | Writes one version into the `go.mod` of each Go module and prints the tags to set (`go-tags.sh v0.2.0`), so that other projects can fetch them. Test: `test-go-tags.sh` | Each `go.mod` that names a module of ours | Nothing |
| `heavy.sh` | Lets at most two heavy commands run at once on this Mac; a third waits. Put it before `timed.sh` | The command's own | Two lock files in `/tmp` |
| `timed.sh` | Runs a command with a time limit and a log file; exit 124 at the limit | The log file | Nothing |
| `check-agent-names.py` | Finds names of agents and model providers in code that should not know them; `--list` shows each one, `--shrink` lowers `agent-names.allow` | Nothing; `--shrink`: `agent-names.allow` | Python, Git |
| `check-design-values.py` | Finds raw design values in the app's views and values of the look before the iRaven design; `--list` shows each one, `--shrink` lowers `design-values.allow` | Nothing; `--shrink`: `design-values.allow` | Python, Git |
| `design-values.allow` | What `check-design-values.py` still allows: per file the count and the list. It only shrinks | | |
| `agent-names.allow` | What `check-agent-names.py` still allows: per file the count and the task that removes it. It only shrinks | | |
| `check-vectors.sh` | Runs every vector of the log and the policy in Swift and in Go (`make vectors`); `go` or `swift` runs one of them | `.build/` | Go, the Swift build |
| `check-injector.sh` | Refuses an `av-injector` that is not the product's build; `make-package.sh` and `make-dmg.sh` run it first | Nothing | None |
| `lib/sign-app.sh` | Signing functions that `make-dmg.sh` sources ([more](lib/README.md)) | The staging folder | Signs |
| `test-go-tags.sh` | Fetches and builds each Go module in an empty project, from a copy of the last commit with the tags of `go-tags.sh` | Nothing; works in a temporary folder | Network for modules that are not in the cache |
| `update-pins.py` | Brings the downloads of the base image, and those of the container images for amd64, to their newest versions, each checked by signature or digest; `--check` only compares. `release.sh` refuses old ones, and the release workflow checks in its first job. `GITHUB_TOKEN`, when set, goes to `api.github.com` only; tests: `test_update_pins.py` | `pins.go`, `pins.json`, `source.go`, the agent files, `chromium.go` | Network |

## How to use it

```sh
scripts/timed.sh 15 .build/gateway-test.log sh -c 'cd gateway && go test ./...'
scripts/test-wrap.sh make lint
scripts/clean-reinstall.sh --dry-run          # says what it would remove
```

## Depends on / used by

- `make release`, `make package-preview`, `make dmg-preview` and `make install-preview` call
  `release.sh`, `make-package.sh`, `make-dmg.sh` and `install-preview.sh`.
- `release.sh` calls `make app`, `make-dmg.sh` and `notarize-package.sh`.
- `make-dmg.sh` and `make-package.sh` take the certificate's name from `APPLE_SIGNING_IDENTITY`
  (and `APPLE_INSTALLER_IDENTITY`). `notarize-package.sh` takes `APPLE_NOTARY_KEY_PATH`,
  `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID` and `APPLE_SIGNING_IDENTITY`. It prints no secret
  value.
- Every released build is signed and notarized. See [packaging](../packaging/README.md).
- Builds and tests run under `timed.sh`.
- Builds need enough free disk; the scripts check it.

## Tests

```sh
python3 -I scripts/check-agent-names.py --self-test
python3 -I scripts/check-design-values.py --self-test
python3 -I scripts/check-readmes.py --self-test
python3 -I scripts/test_chart_release.py
python3 -I scripts/test_update_pins.py
```

The other scripts have no tests of their own. Use the help or dry run flag where a script has one.
