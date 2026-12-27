#!/bin/sh
# Writes the content of the chart's own repository for one version.
#
#   scripts/chart-release.sh <version> <folder>
#
# <version> is N.N.N. <folder> is new, empty, or a checkout of the chart's repository: what is in it
# is replaced, except .git and docs/HANDOVER.md, which belongs to that repository. The same source and version give the same files.
set -eu
fail() { echo "chart-release: $1" >&2; exit 1; }
[ $# -eq 2 ] || fail "usage: chart-release.sh <version> <folder>"
version=$1 out=$2
case $version in *[!0-9.]*) fail "the version is N.N.N" ;; esac
echo "$version" | grep -Eqx '(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)' || fail "the version is N.N.N"
root=$(cd "$(dirname "$0")/.." && pwd)

mkdir -p "$out"
if [ -n "$(ls -A "$out" | grep -vx '\.git' || true)" ]; then
  # Only a folder that already holds this chart is emptied.
  grep -qx 'name: aviary' "$out/Chart.yaml" 2>/dev/null || fail "$out holds something else"
  find "$out" -mindepth 1 -maxdepth 1 ! -name .git ! -name docs -exec rm -rf {} +
  [ ! -e "$out/docs" ] || find "$out/docs" -mindepth 1 -maxdepth 1 ! -name HANDOVER.md -exec rm -rf {} +
fi
cp -R "$root/chart/." "$out/"
cp "$root/LICENSE" "$out/LICENSE"
find "$out" -name .git -prune -o -name .DS_Store -exec rm -f {} +
# The version, and links out of the chart become plain text: the other repository has no such folders.
find "$out" -name .git -prune -o -type f \( -name '*.md' -o -name Chart.yaml \) -print | while IFS= read -r file; do
  sed -E -e "s/^version: .*/version: $version/" -e "s/^appVersion: .*/appVersion: \"$version\"/" \
    -e '/^<!-- source only -->$/,/^<!-- end source only -->$/d' \
    -e 's/(helm (install|upgrade|template) aviary) chart /\1 . /' \
    -e 's/\[([^]]*)\]\((\.\.\/)*\.\.\/(go|deploy|images|docs)\/[^)]*\)/\1 (in the source of Aviary)/g' \
    "$file" > "$file.new"
  mv "$file.new" "$file"
done
find "$out" -name .git -prune -o -type d -exec chmod 755 {} +
find "$out" -name .git -prune -o -type f -exec chmod 644 {} +

# For strangers: no name of ours, and no link that leads nowhere. `chart-check.sh` says which.
"$root/scripts/chart-check.sh" "$out"
