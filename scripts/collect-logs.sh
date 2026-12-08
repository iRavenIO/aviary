#!/bin/sh
# Collects Aviary's system log for a time span into one file (logging plan).
# Usage: scripts/collect-logs.sh [span]   span as for `log show --last`, default 30m.
# The log holds no secret, credential, file content or file name (docs/plans/logging-plan.md).
set -eu
span="${1:-30m}"
out="${TMPDIR:-/tmp}/aviary-log-$(date +%Y%m%d-%H%M%S).txt"
log show --last "$span" --debug --info --style compact \
    --predicate 'subsystem == "com.iraven.aviary"' > "$out"
lines=$(wc -l < "$out" | tr -d ' ')
echo "collect-logs: $lines lines from the last $span in $out"
echo "collect-logs: refusals and errors:"
grep -E " refused | shows: |failed|fault|blocked" "$out" | tail -40 || true
