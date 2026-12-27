#!/bin/sh
# Fetches kube-apiserver, etcd and kubectl for `make test-api`, from the releases of controller-tools
# (kubernetes-sigs), and holds the archive against the hash published in its envtest-releases.yaml.
#
#   scripts/fetch-envtest.sh [<folder>]   default: ~/Library/Caches/aviary-m1/downloads/envtest
#
# The programs land in <folder>/<version>-darwin-arm64. About 51 MB.
set -eu
version=1.37.0
hash=fb38cfacdd71b5e97a4d4cceac861af5f55069cf783f0e49cf181bfc32eb3e557c2091a534dc5d38f1b92c5ba142bc1979f215a5385b3630ea6a661be6fa161b
name=envtest-v$version-darwin-arm64.tar.gz
folder=${1:-$HOME/Library/Caches/aviary-m1/downloads/envtest}
target=$folder/$version-darwin-arm64
[ -x "$target/kube-apiserver" ] && [ -x "$target/etcd" ] && { echo "envtest: $target"; exit 0; }
mkdir -p "$folder"
stage=$(mktemp -d "$folder/fetch.XXXXXX")
trap 'rm -rf "$stage"' EXIT
curl -fsSL --proto =https --max-time 600 -o "$stage/$name" \
  "https://github.com/kubernetes-sigs/controller-tools/releases/download/envtest-v$version/$name"
echo "$hash  $stage/$name" | shasum -a 512 --check --status || { echo "envtest: the archive does not have the pinned hash" >&2; exit 1; }
mkdir "$stage/out"
# Only the three programs, by name, without their folders.
tar -xzf "$stage/$name" -C "$stage/out" --no-same-owner controller-tools/envtest/kube-apiserver controller-tools/envtest/etcd controller-tools/envtest/kubectl
rm -rf "$target"
mv "$stage/out/controller-tools/envtest" "$target"
echo "envtest: $target"
