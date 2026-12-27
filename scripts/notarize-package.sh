#!/bin/bash
# Sends a signed package or disk image to Apple's notary service, waits for the answer and
# staples the ticket to it. This sends the build to Apple. Every release runs it; scripts/release.sh calls it.
#
# The App Store Connect API key and the signer come from these variables:
#
#   APPLE_NOTARY_KEY_PATH    the key file (AuthKey_<id>.p8)
#   APPLE_NOTARY_KEY_ID      the id of the key
#   APPLE_NOTARY_ISSUER_ID   the id of the issuer
#   APPLE_SIGNING_IDENTITY   the Developer ID Application certificate, "... (TEAMID)"
#
# No value of the key is printed.
#
# Usage: scripts/notarize-package.sh <Aviary-...pkg | Aviary-...dmg>
set -euo pipefail

say() { echo "notarize-package: $*"; }
fail() { echo "notarize-package: $*" >&2; exit 1; }

[ $# -eq 1 ] || { echo "usage: scripts/notarize-package.sh <package.pkg>" >&2; exit 64; }
pkg=$1
[ -f "$pkg" ] || fail "$pkg is not a file"
for name in APPLE_NOTARY_KEY_PATH APPLE_NOTARY_KEY_ID APPLE_NOTARY_ISSUER_ID APPLE_SIGNING_IDENTITY; do
  [ -n "${!name:-}" ] || fail "set $name (see the head of this script)"
done
key_path="$APPLE_NOTARY_KEY_PATH"
key_id="$APPLE_NOTARY_KEY_ID"
issuer_id="$APPLE_NOTARY_ISSUER_ID"
[ -f "$key_path" ] || fail "the key file of APPLE_NOTARY_KEY_PATH does not exist"
team_id=$(sed -n 's/.*(\([A-Z0-9]\{10\}\))$/\1/p' <<<"$APPLE_SIGNING_IDENTITY")
[ -n "$team_id" ] || fail "APPLE_SIGNING_IDENTITY does not end in a team id, as \"(ABCDE12345)\""

say "checking the signature first"
case "$pkg" in
  *.dmg)
    /usr/bin/codesign --verify --strict "$pkg" || fail "$pkg is not signed"
    signer=$(/usr/bin/codesign -dv "$pkg" 2>&1)
    if ! grep -qx "TeamIdentifier=$team_id" <<<"$signer"; then
      fail "$pkg is not signed by the team of APPLE_SIGNING_IDENTITY"
    fi
    assess=(--assess --type open --context context:primary-signature --verbose=2) ;;
  *.pkg)
    /usr/sbin/pkgutil --check-signature "$pkg" >/dev/null || fail "$pkg is not signed"
    if ! /usr/sbin/pkgutil --check-signature "$pkg" | grep -q "($team_id)"; then
      fail "$pkg is not signed by the team of APPLE_SIGNING_IDENTITY"
    fi
    assess=(--assess --type install --verbose=2) ;;
  *) fail "$pkg is neither a .pkg nor a .dmg" ;;
esac

log=$(mktemp)
trap 'rm -f "$log"' EXIT
say "sending $pkg to Apple and waiting for the answer"
xcrun notarytool submit "$pkg" --key "$key_path" --key-id "$key_id" --issuer "$issuer_id" \
  --wait --output-format plist >"$log"
status=$(/usr/bin/plutil -extract status raw "$log" 2>/dev/null || echo unknown)
submission=$(/usr/bin/plutil -extract id raw "$log" 2>/dev/null || echo unknown)
say "submission $submission: $status"
if [ "$status" != "Accepted" ]; then
  say "the notary log:"
  xcrun notarytool log "$submission" --key "$key_path" --key-id "$key_id" --issuer "$issuer_id" || true
  exit 1
fi

xcrun stapler staple "$pkg"
xcrun stapler validate "$pkg"
/usr/sbin/spctl "${assess[@]}" "$pkg"
say "done: $pkg is notarized and stapled"
