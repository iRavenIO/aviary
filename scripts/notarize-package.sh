#!/bin/bash
# Sends a signed package or disk image to Apple's notary service, waits for the answer and
# staples the ticket to it. This sends the build to Apple. Every release runs it (owner's rule,
# 7 December 2026); scripts/release.sh calls it.
#
# The App Store Connect key comes from Vault at kv/platform/apple-notary (fields issuer_id,
# key_id, key_path, team_id). VAULT_ADDR and VAULT_TOKEN must be set. No value is printed.
#
# Usage: scripts/notarize-package.sh <Aviary-...pkg | Aviary-...dmg>
set -euo pipefail

say() { echo "notarize-package: $*"; }
fail() { echo "notarize-package: $*" >&2; exit 1; }

[ $# -eq 1 ] || { echo "usage: scripts/notarize-package.sh <package.pkg>" >&2; exit 64; }
pkg=$1
[ -f "$pkg" ] || fail "$pkg is not a file"
command -v vault >/dev/null 2>&1 || fail "the vault command is missing"

field() {
  vault kv get -field="$1" kv/platform/apple-notary 2>/dev/null || fail "Vault has no field $1 at kv/platform/apple-notary"
}
issuer_id=$(field issuer_id)
key_id=$(field key_id)
key_path=$(field key_path)
team_id=$(field team_id)
key_path="${key_path/#\~/$HOME}"
[ -f "$key_path" ] || fail "the key file named in Vault (key_path) does not exist"

say "checking the signature first"
case "$pkg" in
  *.dmg)
    /usr/bin/codesign --verify --strict "$pkg" || fail "$pkg is not signed"
    signer=$(/usr/bin/codesign -dv "$pkg" 2>&1)
    if ! grep -qx "TeamIdentifier=$team_id" <<<"$signer"; then
      fail "$pkg is not signed by the team in Vault"
    fi
    assess=(--assess --type open --context context:primary-signature --verbose=2) ;;
  *.pkg)
    /usr/sbin/pkgutil --check-signature "$pkg" >/dev/null || fail "$pkg is not signed"
    if ! /usr/sbin/pkgutil --check-signature "$pkg" | grep -q "($team_id)"; then
      fail "$pkg is not signed by the team in Vault"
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
