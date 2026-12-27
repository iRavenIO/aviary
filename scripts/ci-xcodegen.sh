#!/bin/sh
# Downloads the pinned XcodeGen, checks its SHA-256 and prints the folder that holds it.
# The runners have no XcodeGen, and a newer one may write another project.
#
#   scripts/ci-xcodegen.sh <new or empty folder>
set -eu
version=2.46.0
sha256=4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806
[ $# -eq 1 ] || { echo "usage: ci-xcodegen.sh <folder>" >&2; exit 2; }
mkdir -p "$1"
curl -fsSL --proto =https --max-time 300 -o "$1/xcodegen.zip" \
  "https://github.com/yonaskolb/XcodeGen/releases/download/$version/xcodegen.zip"
echo "$sha256  $1/xcodegen.zip" | shasum -a 256 --check --status ||
  { echo "ci-xcodegen: the archive does not have the pinned SHA-256" >&2; exit 1; }
unzip -q -o "$1/xcodegen.zip" -d "$1"
(cd "$1/xcodegen/bin" && pwd)
