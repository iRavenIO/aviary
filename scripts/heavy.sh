#!/bin/bash
# Lets at most two heavy commands (Swift and Xcode builds, test suites, VMs) run at once on this Mac.
# A third one waits here. The two places are locks in /tmp, shared with other projects on this Mac.
#
# Usage: scripts/heavy.sh scripts/timed.sh <minutes> <log file> <command> [arguments...]
# The wait for a place does not count against the time limit of timed.sh.
# It waits in the queue of both places at once: the first that comes runs the command, the other wait ends.
# Exit: the command's own status, 143 when it was killed, or 75 when no place was free within two hours.
set -u
[ $# -ge 1 ] || { echo "usage: scripts/heavy.sh <command...>" >&2; exit 2; }
locks=${HEAVY_LOCKS:-/tmp/iraven-heavy}
mine=$(mktemp -d /tmp/iraven-wait.XXXXXX); waits=()
trap 'rm -rf "$mine"' EXIT
trap 'kill "${waits[@]}" 2>/dev/null; exit 143' TERM INT HUP
for place in 1 2; do
  # mkdir decides who began: only one of the two can make the folder, so the command never runs twice.
  lockf -k -s -t 7200 "$locks-$place.lock" /bin/bash -c '
    mkdir "$0/began" 2>/dev/null || exit 0
    echo "$1" >"$0/place"; shift; "$@"; echo "$?" >"$0/status"' "$mine" "$place" "$@" &
  waits+=($!)
done
until [ -s "$mine/place" ]; do
  kill -0 "${waits[0]}" 2>/dev/null || kill -0 "${waits[1]}" 2>/dev/null || break
  sleep 0.5
done
if [ ! -s "$mine/place" ]; then
  echo "heavy.sh: no place was free within two hours" >&2; exit 75
fi
place=$(cat "$mine/place")
kill "${waits[$((2 - place))]}" 2>/dev/null
wait "${waits[$((place - 1))]}"
exit "$(cat "$mine/status" 2>/dev/null || echo 143)"
