#!/bin/bash
# Debug loop for S1_DEBUG=1 runs. Every five seconds it checks the system
# libraries against checksums taken at the start and prints new kernel
# errors. Once programs stop working it goes on with bash builtins.
exec > /dev/hvc0 2>&1
exec 9< /dev/kmsg
while read -r -t 0.2 -u 9 line; do :; done
L=/lib/aarch64-linux-gnu
find $L /usr/bin -maxdepth 1 -type f -print0 | xargs -0 sha256sum > /run/s1-sums 2> /dev/null
echo "DBG baseline of $(wc -l < /run/s1-sums) files"
while true; do
    read -r up _ < /proc/uptime
    if bad=$(sha256sum -c --quiet /run/s1-sums 2>&1); then
        echo "DBG up=$up files=ok"
    else
        echo "DBG up=$up files=CHANGED ${bad:0:400}"
    fi
    while read -r -t 0.2 -u 9 line; do
        case "$line" in *EXT4*|*rror*|*orrupt*|*I/O*|*segfault*|*Oops*|*BUG*|*blk*) echo "DBG kmsg ${line:0:200}";; esac
    done
    read -r -t 5 _ < /dev/hvc0 || true
done
