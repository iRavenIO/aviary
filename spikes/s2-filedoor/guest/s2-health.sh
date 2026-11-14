#!/bin/bash
# Guest health loop, from spike 1, run in every boot. Every few seconds it
# checks system libraries and programs against checksums taken at the start
# and prints new kernel messages that look like errors. While
# /run/s2-health-pause exists (the prepare boot sets it around apt) it skips
# the checksums; when the file goes away it takes a new baseline. Once
# programs stop working it goes on with bash builtins.
exec > /dev/hvc0 2>&1
[ -r /etc/s2.env ] && . /etc/s2.env
INTERVAL=${S2_HEALTH_INTERVAL:-5}
exec 9< /dev/kmsg
while read -r -t 0.2 -u 9 line; do :; done
L=/lib/aarch64-linux-gnu
baseline() {
    find $L /usr/bin -maxdepth 1 -type f -print0 | xargs -0 sha256sum > /run/s2-sums 2> /dev/null
    echo "HEALTH baseline of $(wc -l < /run/s2-sums) files, interval ${INTERVAL}s"
}
baseline
paused=0
while true; do
    read -r up _ < /proc/uptime
    if [ -e /run/s2-health-pause ]; then
        [ $paused = 1 ] || echo "HEALTH up=$up paused"
        paused=1
    else
        if [ $paused = 1 ]; then baseline; paused=0; fi
        if bad=$(sha256sum -c --quiet /run/s2-sums 2>&1); then
            echo "HEALTH up=$up files=ok"
        else
            echo "HEALTH up=$up files=CHANGED ${bad:0:400}"
        fi
    fi
    while read -r -t 0.2 -u 9 line; do
        case "$line" in
            *EXT4*|*rror*|*orrupt*|*I/O*|*segfault*|*Oops*|*BUG*|*blk*|*llegal*|*virtio*|*fuse*|*FUSE*)
                echo "HEALTH kmsg ${line:0:200}";;
        esac
    done
    read -r -t "$INTERVAL" _ < /dev/hvc0 || true
done
