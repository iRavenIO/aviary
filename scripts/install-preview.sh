#!/bin/bash
# Installs the preview build on this Mac (plan M6 part b, ruling P1).
#
# It copies the Debug app to ~/Applications/Aviary.app and links ~/.local/bin/aviary to the
# command wrapper the app writes at its first launch. It starts nothing, needs no sudo and
# never touches ~/.aviary or ~/Library/Application Support/Aviary: the preview keeps its
# files in ~/.aviary-preview and ~/Library/Application Support/Aviary Preview.
#
# Usage, from the repository root, after `make app`: scripts/install-preview.sh
set -euo pipefail

# AVIARY_BUILT names another built app, for a kept build (scripts/reinstall-preview.sh --from).
built="${AVIARY_BUILT:-$PWD/.build/xcode/Build/Products/Debug/Aviary.app}"
target="$HOME/Applications/Aviary.app"
wrapper="$HOME/.aviary-preview/bin/aviary"
link="$HOME/.local/bin/aviary"

if [ ! -d "$built" ]; then
  echo "install-preview: $built is missing. Run 'make app' first." >&2
  exit 1
fi
if pgrep -f "$target/Contents/MacOS/Aviary" >/dev/null 2>&1; then
  echo "install-preview: Aviary is open. Quit it, then run this again." >&2
  exit 1
fi
# Replace only what an earlier run of this script made: a link to the preview's wrapper, and
# an app with the same bundle identifier as the build.
if [ -L "$link" ] && [ "$(readlink "$link")" != "$wrapper" ]; then
  echo "install-preview: $link points somewhere else. It is left alone." >&2
  exit 1
fi
if [ -e "$link" ] && [ ! -L "$link" ]; then
  echo "install-preview: $link exists and is not a link. It is left alone." >&2
  exit 1
fi
bundle_id() { /usr/bin/defaults read "$1/Contents/Info" CFBundleIdentifier 2>/dev/null || true; }
if [ -e "$target" ] && [ "$(bundle_id "$target")" != "$(bundle_id "$built")" ]; then
  echo "install-preview: $target is another app. It is left alone." >&2
  exit 1
fi

mkdir -p "$HOME/Applications" "$HOME/.local/bin"
staging="$HOME/Applications/.Aviary.app.new"
rm -rf "$staging"
cp -R "$built" "$staging"
rm -rf "$target"
mv "$staging" "$target"
ln -sfn "$wrapper" "$link"

echo "install-preview: installed $target"
echo "install-preview: $link points at $wrapper"
echo "install-preview: open the app once; it writes the wrapper and starts its daemon."
echo "install-preview: to turn on shell completion, run: aviary completion install"
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) echo "install-preview: $HOME/.local/bin is not on your PATH; add it to use 'aviary'." >&2 ;;
esac
