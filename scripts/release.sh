#!/bin/bash
# Makes a release of Aviary: the app, the disk image Aviary-<version>.dmg, notarized by Apple
# and stapled. Every released build is notarized.
#
# Run it from the repository root on a clean checkout whose HEAD has a tag N.N.N, pushed.
# It needs the variables that make-dmg.sh and notarize-package.sh name, and it sends the build to
# Apple's notary service.
#
# Usage: scripts/release.sh   (or: make release)
set -euo pipefail

say() { echo "release: $*"; }
fail() { echo "release: $*" >&2; exit 1; }

repo=$(git rev-parse --show-toplevel)
cd "$repo"

tag=$(git describe --tags --exact-match --match '[0-9]*.[0-9]*.[0-9]*' HEAD 2>/dev/null) ||
  fail "HEAD has no tag N.N.N. Tag the commit first (git tag -a 0.14.0)."
[[ "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "tag $tag does not look like N.N.N"
version=$tag
[ -z "$(git status --porcelain --untracked-files=no)" ] || fail "the tree has changes; commit them first"
git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null || fail "tag $tag is not pushed"

# A release never ships an image with old programs. AVIARY_OLD_PINS=1 lets one through, for a
# version that came out after the tests or a publisher that does not answer.
if [ "${AVIARY_OLD_PINS:-}" != 1 ]; then
  make check-pins ||
    fail "the image's downloads are not the newest. Run make update-pins, test, commit, tag again"
fi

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
