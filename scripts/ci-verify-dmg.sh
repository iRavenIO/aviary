#!/bin/bash
# Checks a released disk image as a person's Mac would: the signature, Gatekeeper's answer and
# the stapled ticket of the image, then the signature and the version of the app in it.
#
#   scripts/ci-verify-dmg.sh <Aviary.dmg> <version>
#
# With APPLE_TEAM_ID set, the image and the app must be signed by that team.
set -euo pipefail

fail() { echo "ci-verify-dmg: $*" >&2; exit 1; }
[ $# -eq 2 ] || fail "usage: ci-verify-dmg.sh <dmg> <version>"
dmg=$1 version=$2
[ -f "$dmg" ] || fail "$dmg is missing"

team() {
  [ -n "${APPLE_TEAM_ID:-}" ] || return 0
  /usr/bin/codesign -dv "$1" 2>&1 | grep -qx "TeamIdentifier=$APPLE_TEAM_ID" ||
    fail "$1 is not signed by the team in APPLE_TEAM_ID"
}

/usr/bin/codesign --verify --strict --verbose=2 "$dmg"
team "$dmg"
/usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
xcrun stapler validate "$dmg"

mount=$(mktemp -d)
trap '/usr/bin/hdiutil detach "$mount" -quiet || true; rmdir "$mount" 2>/dev/null || true' EXIT
/usr/bin/hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" -quiet "$dmg"
app=$mount/Aviary.app
/usr/bin/codesign --verify --strict --deep "$app"
team "$app"
shown=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
[ "$shown" = "$version" ] || fail "the app says version $shown, expected $version"
[ -f "$app/Contents/Resources/geocity.bin" ] || fail "the app holds no city file of the map"
echo "ci-verify-dmg: $dmg is signed, assessed, stapled and holds version $version"
