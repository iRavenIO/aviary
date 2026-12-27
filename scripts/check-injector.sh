#!/bin/bash
# Refuses an av-injector that is not the product's. The integration runner uses another build of
# it, which reaches no network; an app that shipped that one could make no connection at all.
#
# A Go binary holds the full names of its functions, also when it is stripped. The product has
# the guarded dial and nothing of the test package. Everything else fails: a file that is missing,
# cannot be read or is no injector.
#
# Usage: scripts/check-injector.sh <path of av-injector>
set -euo pipefail

product='gateway/internal/inject.GuardDial'
test_only='gateway/internal/standin'

fail() { echo "check-injector: $*" >&2; exit 1; }

[ $# -eq 1 ] || fail "usage: scripts/check-injector.sh <path of av-injector>"
[ -f "$1" ] || fail "$1 is missing or is not a file"

# count <text>: the number of lines that hold it. grep ends with 1 for none and 2 for an error.
count() {
  local out status=0
  out=$(LC_ALL=C /usr/bin/grep -a -c -F -e "$1" -- "$2") || status=$?
  [ "$status" -le 1 ] || fail "$2 could not be read"
  echo "$out"
}

found=$(count "$product" "$1")
[ "$found" -gt 0 ] || fail "$1 is not the product's injector: it has no guarded dial"
found=$(count "$test_only" "$1")
[ "$found" -eq 0 ] || fail "$1 is the build of the integration runner; run 'make app' again"
