#!/bin/sh
# Removes the installed preview app and installs the current build again (owner's order of
# 5 December 2026). No sudo. It quits the app, clears a background service that was left
# behind, builds, installs with scripts/install-preview.sh and opens the app.
#
# It keeps what the preview stored (images, runs, settings). With --wipe-data it deletes that
# too: ~/.aviary-preview and ~/Library/Application Support/Aviary Preview. It never touches
# ~/.aviary or ~/Library/Application Support/Aviary.
#
# With --from <Aviary.app> it installs a build that was kept, and builds nothing.
#
# Usage, from the repository root: scripts/reinstall-preview.sh [--wipe-data] [--from <app>]
set -eu

wipe=no
from=""
while [ $# -gt 0 ]; do
  case "$1" in
    --wipe-data) wipe=yes; shift ;;
    --from)
      [ $# -ge 2 ] || { echo "reinstall-preview: --from needs the path of a built app" >&2; exit 64; }
      from=$2; shift 2 ;;
    *) echo "usage: scripts/reinstall-preview.sh [--wipe-data] [--from <Aviary.app>]" >&2; exit 64 ;;
  esac
done
if [ -n "$from" ] && [ ! -d "$from/Contents/MacOS" ]; then
  echo "reinstall-preview: $from is not a built app" >&2
  exit 1
fi

target="$HOME/Applications/Aviary.app"
binary="$target/Contents/MacOS/Aviary"
label_prefix="com.iraven.aviary.preview"

running() { pgrep -f "$binary" >/dev/null 2>&1; }

if running; then
  echo "reinstall-preview: quitting Aviary"
  id=$(/usr/bin/defaults read "$target/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
  if [ -n "$id" ]; then
    /usr/bin/osascript -e "tell application id \"$id\" to quit" >/dev/null 2>&1 || true
  fi
  # The app ends its runs before it closes; that takes up to about 25 seconds.
  tries=0
  while running && [ "$tries" -lt 60 ]; do
    sleep 1
    tries=$((tries + 1))
  done
  if running; then
    echo "reinstall-preview: Aviary did not quit. Quit it by hand, then run this again." >&2
    exit 1
  fi
fi

# A background service that a crash left registered.
for label in $(launchctl list | awk '{print $3}' | grep "^$label_prefix" || true); do
  echo "reinstall-preview: removing the left service $label"
  launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1 || true
done

if [ "$wipe" = yes ]; then
  echo "reinstall-preview: deleting the preview's data (images, runs, settings)"
  for dir in "$HOME/Library/Application Support/Aviary Preview" "$HOME/.aviary-preview"; do
    if [ -e "$dir" ]; then
      # Finished images are sealed against change.
      chflags -R nouchg "$dir" 2>/dev/null || true
      rm -rf "$dir"
    fi
  done
fi

if [ -n "$from" ]; then
  echo "reinstall-preview: installing the kept build $from"
  AVIARY_BUILT=$(cd "$from" && pwd) scripts/install-preview.sh
else
  echo "reinstall-preview: building and installing"
  make install-preview
fi
open "$target"
echo "reinstall-preview: done"
