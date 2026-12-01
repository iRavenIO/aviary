# shellcheck shell=bash disable=SC2034
# Shared by run.sh and host-prepare.sh. Paths, and the Mac's state before a step.

S1_CACHE="${S1_CACHE:-$HOME/Library/Caches/aviary-spikes/s1}"
CACHE="${S2_CACHE:-$HOME/Library/Caches/aviary-spikes/s2}"
S2_CACHE="$CACHE"
M1_CACHE="${M1_CACHE:-$HOME/Library/Caches/aviary-m1}"
IMAGEBUILDER="${S2_IMAGEBUILDER:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/.build/go/avx-imagebuilder}"
PROJECT="${S2_PROJECT:-$CACHE/project/eslint}"   # the test project, cloned on the Mac
SHARE="${S2_SHARE:-$CACHE/vms/s2/share}"         # the share root; holds workspace/ (spec 9.2)
MIN_START_GB="${S2_MIN_START_GB:-10}"

free_gb() { df -k "$CACHE" 2>/dev/null | awk 'NR == 2 { printf "%.1f", $4 / 1048576 }'; }
load1() { sysctl -n vm.loadavg | awk '{ print $2 }'; }

# host_state WHEN: prints free disk, load average and CPU count.
host_state() {
    echo "S2HOST-STATE when=$1 free_gb=$(free_gb) load=$(sysctl -n vm.loadavg | tr -d '{}' | xargs) ncpu=$(sysctl -n hw.ncpu)"
}

# preflight: refuses to go on below MIN_START_GB free or when the 1-minute
# load average is above the CPU count.
preflight() {
    local free load ncpu
    mkdir -p "$CACHE"
    free=$(free_gb)
    load=$(load1)
    ncpu=$(sysctl -n hw.ncpu)
    host_state before
    if awk -v f="$free" -v m="$MIN_START_GB" 'BEGIN { exit !(f < m) }'; then
        echo "refusing: free disk ${free} GB is below ${MIN_START_GB} GB" >&2
        exit 1
    fi
    if awk -v l="$load" -v n="$ncpu" 'BEGIN { exit !(l > n) }'; then
        echo "refusing: 1-minute load average ${load} is above the CPU count ${ncpu}" >&2
        exit 1
    fi
}
