#!/bin/sh
# Prints the section of one version from CHANGELOG.md, without its heading.
# It fails when the file has no such section or the section is empty.
#
#   scripts/ci-release-notes.sh <version> [changelog]
set -eu
[ $# -ge 1 ] || { echo "usage: ci-release-notes.sh <version> [changelog]" >&2; exit 2; }
notes=$(awk -v version="$1" '
  /^## / { found = ($2 == version); next }
  found { print }
' "${2:-CHANGELOG.md}")
[ -n "$(printf '%s' "$notes" | tr -d '[:space:]')" ] ||
  { echo "ci-release-notes: no notes for $1" >&2; exit 1; }
printf '%s\n' "$notes"
