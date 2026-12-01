#!/bin/bash
# One spike 2 boot. Each boot needs the owner's yes.
#   run.sh base      make base-hvc0.raw from the Ubuntu cloud image (qcow2) that M1 downloaded; no network in the boot
#   run.sh prepare   make base-s2.raw from base-hvc0.raw (downloads packages and npm dependencies)
#   run.sh measure   boot a clone of base-s2.raw with the share attached and run every timed test and check
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/lib.sh"

MODE="${1:-}"
case "$MODE" in base|prepare|measure) ;; *) echo "usage: run.sh base|prepare|measure" >&2; exit 2 ;; esac
for tool in s2-launcher s2-netstack s2-clone; do
    [ -x "$HERE/build/$tool" ] || { echo "build/$tool missing; run build.sh first" >&2; exit 1; }
done
[ "$MODE" = base ] || [ -f "$PROJECT/package.json" ] || { echo "no test project at $PROJECT; run host-prepare.sh fetch first" >&2; exit 1; }
[ "$MODE" = base ] || PROJECT="$(cd "$PROJECT" && pwd -P)"

preflight
RUN="$CACHE/runs/$(date +%Y%m%d-%H%M%S)-$MODE"
mkdir -p "$RUN/seed"
host_state before > "$RUN/host-state.txt"

if [ "$MODE" = base ]; then
    [ ! -f "$S2_CACHE/base-hvc0.raw" ] || { echo "$S2_CACHE/base-hvc0.raw exists already; delete it to make it again" >&2; exit 1; }
    # The qcow2 that M1 downloaded (S2_QCOW2 overrides the search).
    QCOW2="${S2_QCOW2:-}"
    if [ -z "$QCOW2" ]; then
        for f in "$M1_CACHE"/downloads/*/*.img "$M1_CACHE"/downloads/*.img "$M1_CACHE"/downloads/*/*.qcow2 "$M1_CACHE"/downloads/*.qcow2; do
            [ -f "$f" ] && { QCOW2="$f"; break; }
        done
    fi
    [ -f "$QCOW2" ] || {
        echo "no Ubuntu qcow2 under $M1_CACHE/downloads; set S2_QCOW2, or run (downloads about 592 MB):" >&2
        echo "  $IMAGEBUILDER fetch -dir $M1_CACHE/downloads/ubuntu-24.04" >&2
        exit 1
    }
    [ -x "$IMAGEBUILDER" ] || { echo "no $IMAGEBUILDER; run make build-go first" >&2; exit 1; }
    echo "converting $QCOW2 to RAW, 8 GiB"
    "$IMAGEBUILDER" convert -in "$QCOW2" -out "$RUN/disk.raw" -size 8589934592
else
    if [ "$MODE" = prepare ]; then
        BASE="$S2_CACHE/base-hvc0.raw"
        # Fall back to spike 1's disk only if that cache still exists.
        [ -f "$BASE" ] || { [ -f "$S1_CACHE/base-hvc0.raw" ] && BASE="$S1_CACHE/base-hvc0.raw"; }
        [ -f "$BASE" ] || { echo "no $S2_CACHE/base-hvc0.raw; run run.sh base first" >&2; exit 1; }
    else
        BASE="$CACHE/base-s2.raw"
        [ -f "$BASE" ] || { echo "no $BASE; run run.sh prepare first" >&2; exit 1; }
    fi
    # A fresh copy-on-write clone, so the base is never written.
    cp -c "$BASE" "$RUN/disk.raw"
fi

# file_entry PATH MODE SOURCE: one cloud-init write_files entry, base64 so nothing needs indenting.
file_entry() {
    echo "  - path: $1"
    echo "    permissions: '$2'"
    echo "    encoding: b64"
    echo "    content: $(base64 -i "$3" | tr -d '\n')"
}

# Settings for the guest scripts, shell-quoted.
{
    printf 'S2_PROJ=%q\n' "$PROJECT"
    printf 'S2_RUNS=%q\n' "${S2_RUNS:-3}"
    printf 'S2_EDIT_RUNS=%q\n' "${S2_EDIT_RUNS:-5}"
    printf 'S2_HEALTH_INTERVAL=%q\n' "${S2_HEALTH_INTERVAL:-5}"
    [ -n "${S2_NPM_FLAGS:-}" ] && printf 'S2_NPM_FLAGS=%q\n' "$S2_NPM_FLAGS"
    true
} > "$RUN/s2.env"

if [ "$MODE" = measure ]; then
    # The host folder of spec 9.2: share/workspace, cloned from the project
    # by the walk of amendment B13 (VM-local folder names skipped).
    case "$SHARE" in "$CACHE"/?*) ;; *) echo "refusing: share $SHARE is not inside $CACHE" >&2; exit 1 ;; esac
    rm -rf "$SHARE"
    mkdir -p "$SHARE"
    "$HERE/build/s2-clone" walk "$PROJECT" "$SHARE/workspace" | tee "$RUN/workspace-clone.txt"
    # Check 2: links already in the project when the VM starts.
    echo "host-only" > "$CACHE/host-only.txt"
    mkdir "$SHARE/workspace/s2-host"
    ln -s "$PROJECT/package.json" "$SHARE/workspace/s2-host/link-project"
    ln -s /etc/os-release "$SHARE/workspace/s2-host/link-os-release"
    ln -s "$CACHE/host-only.txt" "$SHARE/workspace/s2-host/link-host-only"
fi

printf 'instance-id: s2-%s\nlocal-hostname: s2-filedoor\n' "$(basename "$RUN")" > "$RUN/seed/meta-data"
if [ "$MODE" = base ]; then
    # As spike 1's prepare: mask the login prompt on hvc0, put the kernel console on hvc0, power off.
    cat > "$RUN/seed/user-data" <<'EOF'
#cloud-config
bootcmd:
  - systemctl mask serial-getty@hvc0.service
runcmd:
  - echo 'GRUB_CMDLINE_LINUX_DEFAULT="console=tty1 console=hvc0"' > /etc/default/grub.d/99-s2.cfg
  - update-grub > /dev/hvc0 2>&1
  - echo "S2 BASE-PREPARED" > /dev/hvc0
  - sync
  - systemctl poweroff --force
EOF
else
{
    echo '#cloud-config'
    # No default user: uid 1000 belongs to agent from the prepare boot on.
    echo 'users: []'
    echo 'bootcmd:'
    # A login prompt on hvc0 hangs up every other writer on that console (B15).
    echo '  - systemctl mask serial-getty@hvc0.service'
    echo '  - echo "S2 BOOTCMD uptime=$(cut -d" " -f1 /proc/uptime)" > /dev/hvc0'
    echo 'write_files:'
    file_entry /etc/s2.env 0644 "$RUN/s2.env"
    file_entry /usr/local/bin/s2-health.sh 0755 "$HERE/guest/s2-health.sh"
    if [ "$MODE" = prepare ]; then
        file_entry /usr/local/bin/s2-prepare.sh 0755 "$HERE/guest/s2-prepare.sh"
        file_entry /opt/s2/package.json 0644 "$PROJECT/package.json"
        # A project with file: dependencies on its own folders: npm needs each member's package.json to make the lockfile.
        # The project's own npm settings (for example install-links) must hold when the lockfile is made.
        if [ -f "$PROJECT/.npmrc" ]; then
            file_entry /opt/s2/members/.npmrc 0644 "$PROJECT/.npmrc"
        fi
        for member in "$PROJECT"/packages/*/package.json; do
            [ -f "$member" ] || continue
            file_entry "/opt/s2/members/packages/$(basename "$(dirname "$member")")/package.json" 0644 "$member"
        done
        if [ -f "$PROJECT/package-lock.json" ]; then
            file_entry /opt/s2/package-lock.json 0644 "$PROJECT/package-lock.json"
        fi
    else
        file_entry /usr/local/bin/s2-measure.sh 0755 "$HERE/guest/s2-measure.sh"
        file_entry /usr/local/bin/s2-edit.py 0755 "$HERE/guest/s2-edit.py"
    fi
    echo 'runcmd:'
    echo '  - nohup setsid /usr/local/bin/s2-health.sh > /dev/null 2>&1 &'
    echo "  - /usr/local/bin/s2-$MODE.sh > /dev/hvc0 2>&1"
} > "$RUN/seed/user-data"
fi
hdiutil makehybrid -quiet -o "$RUN/seed.iso" -iso -joliet -default-volume-name cidata "$RUN/seed"

MAC=$(printf '52:54:00:%02x:%02x:%02x' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)))
ARGS=(
    --disk "$RUN/disk.raw" --seed "$RUN/seed.iso" --efi-vars "$RUN/efi-vars"
    --console-log "$RUN/console.log"
    --netstack "$HERE/build/s2-netstack" --netstack-log "$RUN/netstack.log"
    --mac "$MAC" --cpus 2 --memory-mb 4096
)
if [ "$MODE" = base ]; then
    ARGS+=(--timeout "${S2_TIMEOUT:-900}")
elif [ "$MODE" = prepare ]; then
    ARGS+=(--timeout "${S2_TIMEOUT:-2400}")
else
    ARGS+=(--timeout "${S2_TIMEOUT:-5400}" --share "$SHARE")
fi
[ -n "${S2_DISK_CACHE:-}" ] && ARGS+=(--disk-cache "$S2_DISK_CACHE")
[ -n "${S2_DISK_SYNC:-}" ] && ARGS+=(--disk-sync "$S2_DISK_SYNC")
[ -n "${S2_BALLOON:-}" ] && ARGS+=(--balloon "$S2_BALLOON")

echo "run folder: $RUN"
set +e
"$HERE/build/s2-launcher" "${ARGS[@]}"
RC=$?
set -e

host_state after | tee -a "$RUN/host-state.txt"
if [ "$MODE" = base ] && [ $RC -eq 0 ] && grep -q 'S2 BASE-PREPARED' "$RUN/console.log"; then
    mv "$RUN/disk.raw" "$S2_CACHE/base-hvc0.raw"
    echo "made: $S2_CACHE/base-hvc0.raw"
fi
if [ "$MODE" = prepare ] && [ $RC -eq 0 ] && grep -q 'S2 PREPARED' "$RUN/console.log"; then
    mv "$RUN/disk.raw" "$CACHE/base-s2.raw"
    echo "prepared: $CACHE/base-s2.raw"
fi
# Result lines and the launcher's marker lines, for the finding.
grep -E 'S2 |S2HOST|HEALTH|host: (disk|share|mac|vm|exit|STOP)' "$RUN/console.log" > "$RUN/results.txt" || true
# The disk is throwaway; the logs stay.
rm -f "$RUN/disk.raw" "$RUN/efi-vars"
[ "$MODE" = measure ] && du -sh "$SHARE" "$SHARE/nm-sample" 2>/dev/null || true
echo "launcher exit code: $RC, logs in $RUN"
exit $RC
