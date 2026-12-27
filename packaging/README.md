# packaging

The files that turn the built programs into an app that can be signed and handed out: the
entitlements, the launchd job of the daemon and the picture of the disk image window.

## What is here

| Path | Content |
|---|---|
| `Aviary.entitlements` | Entitlements of the app: none |
| `aviaryd.entitlements` | Entitlements of the daemon: virtualization |
| `cli.entitlements` | Entitlements of the `aviary` command: none |
| `com.iraven.aviary.daemon.plist` | The launchd job that runs `aviaryd serve` |
| [`artwork/`](artwork/README.md) | The logo as SVG files |
| [`dmg/`](dmg/README.md) | The window of the disk image: its background and layout |

## How to use it

A release is made from a clean checkout whose `HEAD` has a pushed tag `N.N.N`:

```sh
make release        # runs scripts/release.sh
```

[`release.sh`](../scripts/release.sh) does this, in order:

1. `make app` with the version of the tag.
2. [`make-dmg.sh`](../scripts/make-dmg.sh): signs a copy of the app with the Developer ID
   Application identity, builds the image with a link to `/Applications`, and signs the image.
3. [`notarize-package.sh`](../scripts/notarize-package.sh): **sends the image to Apple**, waits
   for "Accepted", staples the ticket and checks it with `spctl`.
4. Prints the path, size and SHA-256.

The result is `.build/installer/premium/Aviary-<version>.dmg`. Nothing is published: handing the
file to someone is a separate step.

It needs the signing identity in the login Keychain, an App Store Connect API key in the `APPLE_NOTARY_*`
variables and the network. The head of each script names its variables.

`make package-preview` makes a signed installer package instead. It does not notarize it.

## Depends on / used by

- [`project.yml`](../project.yml) sets the three entitlement files and copies the launchd job into
  `Contents/Library/LaunchAgents` of the app.
- The integration runner is signed ad hoc with `aviaryd.entitlements`
  (`make integration-build`).

## Rules here

- Every released build is signed with the Developer ID and notarized, with no exception.
- `make package` makes nothing: it says to use `make release` and fails.

## Tests

No test lives here. `tests/security/release-network.sh` checks a Release build of the daemon.
