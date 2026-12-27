#!/bin/bash
# Removes the installed Aviary app and opens a signed package in Installer, so a test starts
# from a clean install (the package from scripts/make-package.sh).
#
# It removes only an app bundle with the same bundle identifier as the one in the package,
# in /Applications (where the package and scripts/install-preview.sh put it) and in
# ~/Applications (where older previews were). It moves the bundle to the Trash, so it can be put back. It never
# touches the Keychain, ~/.aviary or ~/Library/Application Support/Aviary.
#
# With --fresh it also moves the preview's data, ~/.aviary-preview and
# ~/Library/Application Support/Aviary Preview, to a dated backup folder beside each one, so
# the first launch is like a new install. Nothing is deleted.
#
# Usage: scripts/reinstall-from-package.sh [--fresh] <Aviary-...pkg>
set -euo pipefail

say() { echo "reinstall-from-package: $*"; }
fail() { echo "reinstall-from-package: $*" >&2; exit 1; }
usage() { echo "usage: scripts/reinstall-from-package.sh [--fresh] <package.pkg>" >&2; exit 64; }

fresh=no
pkg=""
while [ $# -gt 0 ]; do
  case "$1" in
    --fresh) fresh=yes; shift ;;
    -*) usage ;;
    *) [ -z "$pkg" ] || usage; pkg=$1; shift ;;
  esac
done
[ -n "$pkg" ] || usage
[ -f "$pkg" ] || fail "$pkg is not a file"

user_app="$HOME/Applications/Aviary.app"
system_app="/Applications/Aviary.app"
config_dir="$HOME/.aviary-preview"
data_dir="$HOME/Library/Application Support/Aviary Preview"

# The bundle identifier of the app in the package, from its PackageInfo file.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
(cd "$tmp" && /usr/bin/xar -xf "$pkg" PackageInfo) 2>/dev/null \
  || fail "$pkg is not a component package (no PackageInfo)"
pkg_id=$(sed -n 's/.*<bundle [^>]*id="\([^"]*\)"[^>]*path="\.\/Aviary\.app".*/\1/p' "$tmp/PackageInfo" | head -n 1)
[ -n "$pkg_id" ] || pkg_id=$(sed -n 's/.*<bundle [^>]*path="\.\/Aviary\.app"[^>]*id="\([^"]*\)".*/\1/p' "$tmp/PackageInfo" | head -n 1)
[ -n "$pkg_id" ] || fail "no Aviary.app found in $pkg"
say "the package holds $pkg_id"

# Refuse while any process runs from either installed copy: the app, its daemon, or a helper
# left behind (for example `aviary sign-in`). Each one is named with its pid and the command
# that ends it. The match is on the start of the command line, so /Applications/Aviary.app
# does not match a process of ~/Applications/Aviary.app.
running=""
while read -r pid args; do
  for app in "$user_app" "$system_app"; do
    case "$args" in
      "$app/Contents/"*) running+="  pid $pid: $args"$'\n'"    end it with: kill $pid"$'\n' ;;
    esac
  done
done < <(ps -axww -o pid=,args=)
if [ -n "$running" ]; then
  printf '%s\n' "reinstall-from-package: these processes run from an installed Aviary:" >&2
  printf '%s' "$running" >&2
  fail "quit Aviary, end the processes above, then run this again."
fi

bundle_id() { /usr/bin/defaults read "$1/Contents/Info" CFBundleIdentifier 2>/dev/null || true; }
stamp=$(date +%Y%m%d-%H%M%S)

# Moves a path into the Trash under a name that does not clash with what is there.
to_trash() {
  local path="$1" name
  name="$(basename "$path" .app) $stamp.app"
  mkdir -p "$HOME/.Trash"
  mv "$path" "$HOME/.Trash/$name"
}

for app in "$user_app" "$system_app"; do
  [ -e "$app" ] || continue
  id=$(bundle_id "$app")
  if [ "$id" != "$pkg_id" ]; then
    say "$app is another app ($id). It is left alone."
    continue
  fi
  if to_trash "$app" 2>/dev/null; then
    say "moved $app to the Trash"
    continue
  fi
  # A shell without Full Disk Access may not write to ~/.Trash. Then the old copy goes to a
  # dated folder in ~/Applications, under a name without .app, so LaunchServices no longer
  # offers it and it cannot start a second background service.
  if [ "$app" = "$user_app" ]; then
    aside="$HOME/Applications/Aviary old $stamp.app.removed"
    [ -e "$aside" ] && fail "$aside exists already"
    if mv "$app" "$aside" 2>/dev/null; then
      say "could not move $app to the Trash; moved it to $aside instead. Delete that folder in Finder when you like."
      continue
    fi
  fi
  fail "could not move $app to the Trash. Drag it to the Trash in Finder, then run this again."
done

if [ "$fresh" = yes ]; then
  for dir in "$config_dir" "$data_dir"; do
    case "$dir" in
      "$HOME/.aviary" | "$HOME/Library/Application Support/Aviary") fail "refusing to move $dir" ;;
    esac
    [ -e "$dir" ] || continue
    backup="$dir backup $stamp"
    [ -e "$backup" ] && fail "$backup exists already"
    mv "$dir" "$backup"
    say "moved $dir to $backup"
  done
fi

say "opening $pkg in Installer"
/usr/bin/open "$pkg"
say "after the install, open Aviary from /Applications ($system_app). Do not open any other copy:"
say "two copies share one background service, and one copy stops the other's."
