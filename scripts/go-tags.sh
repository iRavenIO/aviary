#!/bin/sh
# Gives the Go modules of this repository one version, so that other projects can fetch them.
#
#   scripts/go-tags.sh vN.N.N
#
# It writes the version into every go.mod that names a module of ours and prints the tags to set, those without a need
# for another one first. The replace lines stay: they count only for work in this repository. It commits nothing and sets
# no tag. Commit the changes, set all the tags on that one commit, and push them together.
set -eu
fail() { echo "go-tags: $1" >&2; exit 1; }
[ $# -eq 1 ] || fail "usage: go-tags.sh vN.N.N"
version=$1
echo "$version" | grep -Eqx 'v0\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)' || fail "the version is v0.N.N"
cd "$(dirname "$0")/.."
ours=github.com/iRavenIO/aviary

# go/together holds only tests, and nobody fetches it.
modules=$(echo gateway $(git ls-files | sed -n -E 's,^(go/[a-z]+)/go\.mod$,\1,p' | grep -vx go/together))
for m in $modules; do
  [ -z "$(git tag -l "$m/$version")" ] || fail "the tag $m/$version exists"
done

git ls-files '*go.mod' | while IFS= read -r file; do
  sed -E "/=>/!s,($ours/[a-z/]+) v[^ ]+,\1 $version," "$file" > "$file.new"
  cat "$file.new" > "$file"
  rm "$file.new"
done

needs() { sed -n -E "/=>/!s,.*$ours/([a-z/]+) v.*,\1,p" "$1/go.mod"; }
left=$modules
while [ -n "$left" ]; do
  now= later=
  for m in $left; do
    ready=yes
    for n in $(needs "$m"); do
      case " $left " in *" $n "*) ready= ;; esac
    done
    if [ -n "$ready" ]; then now="$now $m"; else later="$later $m"; fi
  done
  # What is left needs each other, such as go/client and go/core.
  [ -n "$now" ] || { now=$later; later=; }
  for m in $now; do echo "$m/$version"; done
  left=${later# }
done
