#!/bin/sh
# Fetches and builds each Go module of this repository in an empty project outside it, as another project would: from a
# local copy with the version and the tags of go-tags.sh. Uncommitted changes are not in it.
set -eu
GO=${GO:-go}
root=$(cd "$(dirname "$0")/.." && pwd)
version=v0.999.0
ours=github.com/iRavenIO/aviary
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir "$work/copy"
git -C "$root" archive HEAD | tar -x -C "$work/copy"
cd "$work/copy"
git init -q
git config user.name test
git config user.email test@example.invalid
git add -A -f
git commit -qm copy
scripts/go-tags.sh "$version" > "$work/tags"
git commit -qam "$version"
while IFS= read -r tag; do git tag "$tag"; done < "$work/tags"

# The repository is the copy, for Git only; what the copy needs from others comes from the machine's own cache or the proxy.
# The cache of this test is its own: the version is not a real one.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$work/copy.insteadOf" GIT_CONFIG_VALUE_0="https://$ours"
GOPROXY="file://$($GO env GOMODCACHE)/cache/download,https://proxy.golang.org"
export GOPROXY GONOPROXY="$ours" GONOSUMDB="$ours" GOMODCACHE="$work/cache" GOWORK=off GOFLAGS="-modcacherw -trimpath"
while IFS= read -r tag; do
  module=$ours/${tag%/*}
  project=$work/project/${tag%/*}
  mkdir -p "$project"
  cd "$project"
  "$GO" mod init example.invalid/project 2> /dev/null
  "$GO" get "$module/...@$version" > "$work/log" 2>&1 || { cat "$work/log"; echo "test-go-tags: $module cannot be fetched" >&2; exit 1; }
  "$GO" build "$module/..."
  echo "ok $module"
done < "$work/tags"

# One program that uses what it fetched.
cd "$work/project/go/files"
cat > main.go <<'GO'
package main

import (
	"context"
	"fmt"
	"os"

	"github.com/iRavenIO/aviary/go/files/archive"
)

func main() {
	most := archive.DefaultMost()
	spool, err := archive.NewSpool(os.TempDir(), most.Bytes)
	if err != nil {
		panic(err)
	}
	defer spool.Close()
	tree, err := archive.Unpack(context.Background(), os.Stdin, spool, most)
	if err != nil {
		panic(err)
	}
	for _, e := range tree.Entries {
		fmt.Println(e.Path)
	}
}
GO
mkdir "$work/in"
echo one > "$work/in/a file"
# Into a file: the tar of macOS fills a pipe up with zeros behind the gzip, and those are refused.
# COPYFILE_DISABLE keeps it from adding a file with the attributes of macOS.
COPYFILE_DISABLE=1 tar -czf "$work/in.tar.gz" -C "$work/in" "a file"
got=$("$GO" run . < "$work/in.tar.gz")
[ "$got" = "a file" ] || { echo "test-go-tags: the program answered: $got" >&2; exit 1; }
echo "ok a program with go/files"
