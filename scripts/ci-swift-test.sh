#!/bin/bash
# Runs `swift test` with a time limit. A test that hangs is named, with the stacks of its process: without this a
# hung job says nothing. The log goes to the output when a test fails.
#
# Usage: scripts/ci-swift-test.sh <minutes> <log file> [arguments of swift test...]
set -u
[ $# -ge 2 ] || { echo "usage: scripts/ci-swift-test.sh <minutes> <log> [arguments...]" >&2; exit 2; }
minutes=$1; log=$2; shift 2
mkdir -p "$(dirname "$log")"
# The process and all below it. Never by name: another checkout may be testing at the same time.
below() { local child; for child in $(pgrep -P "$1"); do below "$child"; done; echo "$1"; }
swift test "$@" > "$log" 2>&1 &
pid=$!
end=$((SECONDS + minutes * 60))
while kill -0 "$pid" 2>/dev/null; do
  if [ "$SECONDS" -ge "$end" ]; then
    echo "The tests did not end within $minutes minutes. Begun and not ended:"
    # The names of a Swift Testing line: "Test name() started." and "Test name() passed after ...".
    sed -nE 's/^[^ ]+ +Test (.*) (started|passed after .*|failed after .*|skipped.*)\.?$/\1|\2/p' "$log" |
      awk -F'|' '$2 ~ /^started/ {open[$1]++; next} {open[$1]--} END {for (n in open) if (open[n] > 0) print "  " n}' | sort
    all=$(below "$pid")
    for test in $all; do
      echo "== stacks of process $test: $(ps -o comm= -p "$test")"
      sample "$test" 2 2>/dev/null | sed -n '/^Call graph/,/^Total number/p' | head -n 400
    done
    # shellcheck disable=SC2086 # one word for each process
    kill -TERM $all 2>/dev/null
    echo "The last lines of the log:"
    tail -n 40 "$log"
    exit 124
  fi
  sleep 2
done
wait "$pid"; status=$?
if [ "$status" -ne 0 ]; then cat "$log"; else grep -E 'Test run with' "$log"; fi
exit "$status"
