#!/bin/bash
# Builds the app when a source file is newer than the built app, makes the signed disk image
# (scripts/make-dmg.sh) and opens it, so Aviary can be dragged to Applications.
#
# It removes nothing. Run scripts/clean-reinstall.sh --remove-only first for a clean install.
# It refuses while an Aviary.app is installed, so two copies never share one background service.
#
# Usage, from the repository root: scripts/install-aviary.sh [--dry-run]
set -euo pipefail

say() { echo "install-aviary: $*"; }
fail() { echo "install-aviary: $*" >&2; exit 1; }

dry=no
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry=yes ;;
    *) echo "usage: scripts/install-aviary.sh [--dry-run]" >&2; exit 64 ;;
  esac
done

repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"
built="${AVIARY_BUILT:-$repo/.build/xcode/Build/Products/Debug/Aviary.app}"
out_dir="$repo/.build/installer/premium"

for app in "$HOME/Applications/Aviary.app" "/Applications/Aviary.app"; do
  [ ! -e "$app" ] || fail "$app is still installed. Run scripts/clean-reinstall.sh --remove-only first."
done

need_build=no
if [ ! -f "$built/Contents/Info.plist" ]; then
  need_build=yes
elif [ -n "$(find apps daemon cli gateway guest shared -type f -newer "$built/Contents/Info.plist" -print -quit 2>/dev/null)" ]; then
  need_build=yes
fi
if [ "$dry" = yes ]; then
  say "would run: $([ "$need_build" = yes ] && echo "make app, then ")scripts/make-dmg.sh, then open the newest .dmg in $out_dir"
  exit 0
fi
[ "$need_build" = no ] || make app
scripts/make-dmg.sh
# shellcheck disable=SC2012 # the names are Aviary-<version>[-<commit>].dmg
dmg=$(ls -t "$out_dir"/Aviary-*.dmg 2>/dev/null | head -n 1 || true)
[ -n "$dmg" ] || fail "no disk image in $out_dir"
/usr/bin/open "$dmg"
say "Drag Aviary to Applications, then open it from there."
