#!/bin/bash
# Runs a command with a time limit and its output in a log file, so a hung test cannot run for
# hours unnoticed. On the limit it kills the command and its children and says so.
#
# Usage: scripts/timed.sh <minutes> <log file> <command> [arguments...]
# Exit: the command's own status, or 124 when the limit was reached.
set -u
[ $# -ge 3 ] || { echo "usage: scripts/timed.sh <minutes> <log> <command...>" >&2; exit 2; }
minutes=$1; log=$2; shift 2
mkdir -p "$(dirname "$log")"
"$@" > "$log" 2>&1 &
pid=$!
# The note goes into the log before the kill: the check below runs as soon as the command dies.
( sleep $((minutes * 60)) || exit; echo "timed.sh: killed after $minutes min" >> "$log"
  pkill -TERM -P "$pid" 2>/dev/null; kill -TERM "$pid" 2>/dev/null
  sleep 10; pkill -KILL -P "$pid" 2>/dev/null; kill -KILL "$pid" 2>/dev/null ) \
  > /dev/null 2>&1 < /dev/null &
watcher=$!; disown "$watcher" 2>/dev/null
wait "$pid"; status=$?
# Its sleep first: without a parent it would live on until the limit.
pkill -P "$watcher" 2>/dev/null; kill "$watcher" 2>/dev/null
if grep -q "timed.sh: killed after" "$log"; then
  echo "TIMEOUT after $minutes min: $*  (log: $log)"; exit 124
fi
echo "exit $status: $*  (log: $log)"
exit "$status"
