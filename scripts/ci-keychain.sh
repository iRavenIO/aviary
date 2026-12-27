#!/bin/bash
# The signing certificate and the notary key of one release run. For a runner that is thrown
# away, not for a person's Mac: it changes the keychain search list.
#
#   scripts/ci-keychain.sh create <folder>   reads CERTIFICATE_P12 (base64), CERTIFICATE_PASSWORD
#                                            and NOTARY_KEY (the text of the .p8 file)
#   scripts/ci-keychain.sh delete <folder>   removes the keychain and the folder
#
# `create` writes <folder>/notary-key.p8 and <folder>/identity, the name of the Developer ID
# Application certificate. Secrets reach `security` on standard input, so that no command line
# and no log holds one.
set -euo pipefail

fail() { echo "ci-keychain: $*" >&2; exit 1; }
[ $# -eq 2 ] || fail "usage: ci-keychain.sh create|delete <folder>"
folder=$2
keychain=$folder/signing.keychain-db

# A value inside double quotes, as `security -i` reads its lines.
quoted() {
  local value=${1//\\/\\\\}
  printf '"%s"' "${value//\"/\\\"}"
}

case $1 in
  create)
    : "${CERTIFICATE_P12:?is empty}" "${CERTIFICATE_PASSWORD:?is empty}" "${NOTARY_KEY:?is empty}"
    umask 077
    mkdir -p "$folder"
    printf '%s' "$CERTIFICATE_P12" | base64 --decode > "$folder/certificate.p12"
    printf '%s\n' "$NOTARY_KEY" > "$folder/notary-key.p8"
    password=$(openssl rand -hex 24)
    {
      echo "create-keychain -p $password $(quoted "$keychain")"
      echo "set-keychain-settings -lut 21600 $(quoted "$keychain")"
      echo "unlock-keychain -p $password $(quoted "$keychain")"
      echo "import $(quoted "$folder/certificate.p12") -k $(quoted "$keychain") -f pkcs12 -P $(quoted "$CERTIFICATE_PASSWORD") -T /usr/bin/codesign"
      echo "set-key-partition-list -S apple-tool:,apple: -s -k $password $(quoted "$keychain")"
    } | security -i > /dev/null
    rm -f "$folder/certificate.p12"
    # codesign looks in the search list only.
    security list-keychains -d user -s "$keychain" login.keychain-db
    identity=$(security find-identity -v -p codesigning "$keychain" |
      sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1)
    [ -n "$identity" ] || fail "the certificate holds no usable Developer ID Application identity"
    printf '%s\n' "$identity" > "$folder/identity"
    ;;
  delete)
    [ ! -f "$keychain" ] || security delete-keychain "$keychain"
    rm -rf "$folder"
    ;;
  *) fail "usage: ci-keychain.sh create|delete <folder>" ;;
esac
