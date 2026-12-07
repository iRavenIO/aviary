#!/bin/bash
# Makes a release of Aviary: the app, the disk image Aviary-<version>.dmg, notarized by Apple
# and stapled (owner's rule, 7 December 2026: every released build is notarized).
#
# Run it from the repository root on a clean checkout whose HEAD has a tag vN.N.N, pushed.
# The owner gave a standing go-ahead to send release builds to Apple's notary service.
#
# Usage: scripts/release.sh   (or: make release)
set -euo pipefail

say() { echo "release: $*"; }
fail() { echo "release: $*" >&2; exit 1; }

repo=$(git rev-parse --show-toplevel)
cd "$repo"

tag=$(git describe --tags --exact-match --match 'v[0-9]*.[0-9]*.[0-9]*' HEAD 2>/dev/null) ||
  fail "HEAD has no tag vN.N.N. Tag the commit first (git tag v0.1.0)."
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "tag $tag does not look like vN.N.N"
version=${tag#v}
[ -z "$(git status --porcelain --untracked-files=no)" ] || fail "the tree has changes; commit them first"
git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null || fail "tag $tag is not pushed"

say "building Aviary $version ($tag)"
make app VERSION="$version"
git checkout -- Package.resolved 2>/dev/null || true

built=.build/xcode/Build/Products/Debug/Aviary.app
shown=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$built/Contents/Info.plist")
[ "$shown" = "$version" ] || fail "the app says version $shown, expected $version"

scripts/make-dmg.sh
dmg=.build/installer/premium/Aviary-$version.dmg
[ -f "$dmg" ] || fail "$dmg was not made"

scripts/notarize-package.sh "$dmg"

say "done: $dmg"
say "size: $(stat -f %z "$dmg") bytes"
say "sha256: $(shasum -a 256 "$dmg" | cut -d' ' -f1)"
