#!/bin/bash
# Downloads the Ubuntu 24.04 arm64 cloud image into the cache, verifies it
# against the signed SHA256SUMS and converts it to a RAW base disk.
set -euo pipefail

CACHE="${S1_CACHE:-$HOME/Library/Caches/aviary-spikes/s1}"
BASE=https://cloud-images.ubuntu.com/noble/current
IMG=noble-server-cloudimg-arm64.img
# UEC Image Automatic Signing Key <cdimage@ubuntu.com>
KEY=D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81

mkdir -p "$CACHE/keyring"
chmod 700 "$CACHE/keyring"
cd "$CACHE"

curl -fsSL -o SHA256SUMS "$BASE/SHA256SUMS"
curl -fsSL -o SHA256SUMS.gpg "$BASE/SHA256SUMS.gpg"
[ -f "$IMG" ] || curl -fL --progress-bar -o "$IMG" "$BASE/$IMG"

GPG=(gpg --homedir "$CACHE/keyring" --batch --no-autostart)
if ! "${GPG[@]}" --list-keys "$KEY" >/dev/null 2>&1; then
    curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x$KEY" | "${GPG[@]}" --import
fi
"${GPG[@]}" --status-fd 1 --verify SHA256SUMS.gpg SHA256SUMS 2>/dev/null | grep -q "VALIDSIG $KEY" \
    || { echo "signature on SHA256SUMS is not valid for key $KEY" >&2; exit 1; }
echo "signature: SHA256SUMS is signed by $KEY"

grep " \*$IMG\$" SHA256SUMS | shasum -a 256 -c -

qemu-img convert -f qcow2 -O raw "$IMG" base.raw
qemu-img resize -f raw base.raw 8G
ls -lh "$CACHE"
du -sh "$CACHE"
