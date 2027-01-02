#!/bin/bash
# Runs every vector (the suites and modules listed below) against the Swift code and the Go code.
# Both languages always run, so one that differs does not hide the other. A change of the code in one
# language alone, or of a vector alone, fails it. The start of an agent and its start plan have vectors for Swift only.
#
# Usage: scripts/check-vectors.sh          both languages (`make vectors`)
#        scripts/check-vectors.sh go       Go alone, in about a minute
#        scripts/check-vectors.sh swift    Swift alone
set -u
cd "$(dirname "$0")/.." || exit 2
export GOTOOLCHAIN=local GOWORK=off
go=${GO:-/opt/homebrew/bin/go}
log=.build/logs/vectors-swift.log
# A new set of vectors is added here, and in the Makefile when `vectors-write` writes it.
suites=(AviaryCLITests.RecordVectorTests AviaryConfigTests.PolicyVectorTests AviaryRunsTests.AgentStartGoldenTests
  AviaryRunsTests.RunStartPlanVectorTests AviaryRunsTests.AgentFilesVectorTests
  AviaryConfigTests.DefaultsVectorTests AviaryGatewayTests.EventVectorTests)
modules=(record policy defaults events agentdef)
failed=()

check_go() {
  for module in "${modules[@]}"; do
    echo "vectors: go/$module"
    # -count=1: the vectors lie outside the module, so Go would give a cached answer after a change.
    (cd "go/$module" && "$go" test -count=1 ./...) || failed+=("Go (go/$module)")
  done
}

check_swift() {
  echo "vectors: Swift"
  mkdir -p "$(dirname "$log")"
  filters=()
  for suite in "${suites[@]}"; do filters+=(--filter "^${suite/./\\.}/"); done
  # Into a file, not through a pipe: a pipe can stand still when a child process keeps it open.
  if NO_COLOR=1 swift test "${filters[@]}" > "$log" 2>&1; then tail -n 20 "$log"
  else cat "$log"; failed+=(Swift); fi
  # A filter that matches nothing passes: a suite that was renamed would no longer be checked.
  for suite in "${suites[@]#*.}"; do
    grep -qE "Suite \"?$suite\"? (passed|failed)" "$log" || failed+=("Swift: the suite $suite did not run")
  done
}

case "${1:-all}" in
  all) check_go; check_swift ;;
  go) check_go ;;
  swift) check_swift ;;
  *) echo "usage: scripts/check-vectors.sh [go|swift]" >&2; exit 2 ;;
esac
if [ ${#failed[@]} -gt 0 ]; then
  printf 'vectors: failed: %s\n' "${failed[@]}" >&2; exit 1
fi
echo "vectors: passed"
