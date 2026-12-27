#!/bin/sh
# Holds the folder of the chart's own repository to what a stranger may read.
#
#   scripts/chart-check.sh <folder>
#
# No command for a folder that only the source has, and no relative link that leads nowhere.
# CHART_CHECK_NAMES, an extended regular expression such as 'alice|ops-team', names words that the
# chart must not hold.
set -eu
[ $# -eq 1 ] || { echo "usage: chart-check.sh <folder>" >&2; exit 1; }
out=$1
bad=0
say() { echo "chart-check: $1" >&2; bad=1; }
if [ -z "${CHART_CHECK_NAMES:-}" ]; then
  echo "chart-check: CHART_CHECK_NAMES is not set, so no name is looked for" >&2
elif found=$(grep -rnIwiE --exclude-dir=.git --exclude=LICENSE "$CHART_CHECK_NAMES" "$out"); then
  say "a name that the chart must not hold: $found"
fi
if found=$(grep -rnIE --exclude-dir=.git --include='*.md' 'cd go/|cp go/| aviary chart |source only' "$out"); then
  say "a path of the source: $found"
fi
list=$(mktemp)
trap 'rm -f "$list"' EXIT
find "$out" -name .git -prune -o -type f -name '*.md' -print > "$list"
while IFS= read -r file; do
  for link in $(grep -oE '\]\([^)[:space:]]+\)' "$file" | sed -e 's/^](//' -e 's/)$//' -e 's/#.*//' || true); do
    case $link in *:*) continue ;; esac
    [ -e "$(dirname "$file")/$link" ] || say "$file: the link $link leads nowhere"
  done
done < "$list"
[ "$bad" -eq 0 ]
