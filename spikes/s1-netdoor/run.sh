#!/bin/bash
# Boots one VM from a fresh clone of the base disk and runs the guest checks.
#   run.sh control   the netstack stays up for the whole run
#   run.sh kill      the netstack is killed when phase A is done
#   run.sh prepare   make base-hvc0.raw, a base disk whose kernel console is hvc0
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

MODE="${1:-control}"
CACHE="${S1_CACHE:-$HOME/Library/Caches/aviary-spikes/s1}"
SPEED_URL="${S1_SPEED_URL:-https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-arm64.img}"
RUN="$CACHE/runs/$(date +%Y%m%d-%H%M%S)-$MODE"

BASE="$CACHE/${S1_BASE:-base.raw}"
[ "$MODE" = prepare ] && BASE="$CACHE/base.raw"
[ -f "$BASE" ] || { echo "no base disk; run fetch-image.sh first" >&2; exit 1; }
mkdir -p "$RUN/seed"

# A fresh copy-on-write clone, so every boot is a first boot.
cp -c "$BASE" "$RUN/disk.raw"

MAC=$(printf '52:54:00:%02x:%02x:%02x' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)))

# cloud-init NoCloud seed: an ISO 9660 image labelled cidata.
printf 'instance-id: s1-%s\nlocal-hostname: s1-netdoor\n' "$(basename "$RUN")" > "$RUN/seed/meta-data"
if [ "$MODE" = prepare ]; then
    cat > "$RUN/seed/user-data" <<'EOF'
#cloud-config
bootcmd:
  - systemctl mask serial-getty@hvc0.service
runcmd:
  - echo 'GRUB_CMDLINE_LINUX_DEFAULT="console=tty1 console=hvc0"' > /etc/default/grub.d/99-s1.cfg
  - update-grub > /dev/hvc0 2>&1
  - echo "S1 PREPARED" > /dev/hvc0
  - sync
  - systemctl poweroff --force
EOF
else
{
    echo '#cloud-config'
    echo 'bootcmd:'
    # A login prompt on hvc0 hangs up every other writer on that console.
    echo '  - systemctl mask serial-getty@hvc0.service'
    echo '  - echo "S1 BOOTCMD uptime=$(cut -d" " -f1 /proc/uptime)" > /dev/hvc0'
    echo 'write_files:'
    echo '  - path: /usr/local/bin/s1-test.sh'
    echo "    permissions: '0755'"
    echo '    content: |'
    sed 's/^/      /' "$HERE/guest/s1-test.sh"
    echo '  - path: /usr/local/bin/s1-debug.sh'
    echo "    permissions: '0755'"
    echo '    content: |'
    sed 's/^/      /' "$HERE/guest/s1-debug.sh"
    echo 'runcmd:'
    if [ -n "${S1_DEBUG:-}" ]; then
        echo '  - nohup setsid /usr/local/bin/s1-debug.sh > /dev/null 2>&1 &'
    fi
    echo "  - S1_STACK_RUNS='${S1_STACK_RUNS:-3}' S1_WAN_RUNS='${S1_WAN_RUNS:-3}' S1_NO_POWEROFF='${S1_NO_POWEROFF:-}' S1_SPEED_URL='$SPEED_URL' /usr/local/bin/s1-test.sh > /dev/hvc0 2>&1"
} > "$RUN/seed/user-data"
fi
hdiutil makehybrid -quiet -o "$RUN/seed.iso" -iso -joliet -default-volume-name cidata "$RUN/seed"

ARGS=(
    --disk "$RUN/disk.raw" --seed "$RUN/seed.iso" --efi-vars "$RUN/efi-vars"
    --console-log "$RUN/console.log"
    --netstack "$HERE/build/s1-netstack" --netstack-log "$RUN/netstack.log"
    --mac "$MAC" --cpus 2 --memory-mb 4096 --timeout "${S1_TIMEOUT:-900}"
)
[ "$MODE" = kill ] && ARGS+=(--kill-on "S1 PHASE-A-DONE")
[ -n "${S1_BALLOON:-}" ] && ARGS+=(--balloon "$S1_BALLOON")
[ -n "${S1_DISK_CACHE:-}" ] && ARGS+=(--disk-cache "$S1_DISK_CACHE")
[ -n "${S1_DISK_SYNC:-}" ] && ARGS+=(--disk-sync "$S1_DISK_SYNC")
[ -n "${S1_PCAP:-}" ] && ARGS+=(--pcap "$RUN/frames.pcap")

echo "run folder: $RUN"
set +e
"$HERE/build/s1-launcher" "${ARGS[@]}"
RC=$?
set -e

if [ "$MODE" = prepare ] && [ $RC -eq 0 ] && grep -q 'S1 PREPARED' "$RUN/console.log"; then
    mv "$RUN/disk.raw" "$CACHE/base-hvc0.raw"
    echo "prepared: $CACHE/base-hvc0.raw"
fi
# The disk is throwaway; the logs stay.
rm -f "$RUN/disk.raw" "$RUN/efi-vars"
echo "launcher exit code: $RC, logs in $RUN"
exit $RC
