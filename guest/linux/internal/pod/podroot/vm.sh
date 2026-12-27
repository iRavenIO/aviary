#!/bin/bash
# Runs container.sh in a small VM on a Mac, with a disk that Aviary built. It uses no daemon, no network, no
# Keychain and no installed Aviary.
#
#   vm.sh <disk.raw of a base image> <folder for the run> [minutes]
#
# The disk is copied and the copy is removed. The console is <folder>/console.log. Exit 0: every test passed.
set -euo pipefail
[ $# -ge 2 ] && [ -f "$1" ] || { echo "usage: vm.sh <disk.raw> <folder> [minutes]" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
base=$1
minutes=${3:-20}
free=$(df -g "$(dirname "$2")" | awk 'NR == 2 { print $4 }')
[ "$free" -ge 12 ] || { echo "vm.sh: $free GB are free, it needs 12" >&2; exit 1; }
mkdir -p "$2/seed"
run=$(cd "$2" && pwd)
trap 'rm -rf "$run/disk.raw" "$run/disk.raw.efi" "$run/seed" "$run/seed.img"' EXIT

(cd "$here/../../.." && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 \
  go test -c -tags podroot -o "$run/seed/pod.test" ./internal/pod)
# The programs of a run together (go/together), after the tests of the guest alone.
root=$(cd "$here/../../../../.." && pwd)
mkdir "$run/seed/programs"
into() { # <module> <tags> <program>
  (cd "$root/$1" && GOWORK=off CGO_ENABLED=0 GOOS=linux GOARCH=arm64 \
    go build -trimpath -ldflags="-s -w" -tags "$2" -o "$run/seed/programs/$3" "./cmd/$3")
}
into guest/linux "" aviary-guest
into go/keeper "" aviary-keeper
into go/core "" aviary-core
into go/client "" aviary-run
into gateway "" av-netstack
into gateway "" av-proxy
into gateway aviary_standin av-injector
cp -R "$root/apps/Aviary/Resources/rules" "$run/seed/programs/rules"
(cd "$root/go/together" && GOWORK=off CGO_ENABLED=0 GOOS=linux GOARCH=arm64 \
  go test -c -tags podroot -ldflags="-s -w" -o "$run/seed/together.test" .)
xcrun swiftc -O -o "$run/vm" "$here/vm.swift"
codesign --force --sign - --entitlements "$here/vm.entitlements" "$run/vm"

rm -f "$run/disk.raw"
cp -c "$base" "$run/disk.raw" # shares its blocks with the image
chflags nouchg "$run/disk.raw"
chmod 600 "$run/disk.raw"
python3 -I "$here/boot.py" "$run/disk.raw"

# The second disk: 4096 bytes of script, then an archive with what it needs.
cp "$here/container.sh" "$run/seed/"
{
  cat <<END
exec >/dev/hvc0 2>&1
mount -o remount,rw /
systemctl start dbus.socket dbus.service systemd-logind.service # for the runtime of the containers
mkdir -p /root/podroot && cd /root/podroot
dd if=/dev/vdb bs=4096 skip=1 status=none | tar x
bash container.sh pod.test
echo "podroot status \$?"
echo "=== together"
AVIARY_TOGETHER_PROGRAMS=\$PWD/programs ./together.test -test.v -test.timeout 12m -test.run Pods
echo "together status \$?"
sync
exit 0
END
  head -c 4096 /dev/zero | tr '\0' '\n'
} | head -c 4096 >"$run/seed.img"
COPYFILE_DISABLE=1 tar --no-xattrs -c -C "$run/seed" -f - pod.test container.sh programs together.test >>"$run/seed.img"
truncate -s "$((($(stat -f %z "$run/seed.img") / 4096 + 16) * 4096))" "$run/seed.img"
"$run/vm" "$run/disk.raw" "$run/seed.img" "$run/console.log" "$minutes"
tr -d '\r' <"$run/console.log" | grep -E '^ *(---|===) |^(podroot|together) status' || true
tr -d '\r' <"$run/console.log" | grep -qx 'podroot status 0'
tr -d '\r' <"$run/console.log" | grep -qx 'together status 0'
