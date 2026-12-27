#!/bin/bash
# Makes a signed disk image of the built app, in the form a person downloads: a window with
# the Aviary icon, an arrow and the Applications folder, on Aviary's own background. The
# person drags Aviary to Applications; no administrator password is needed.
#
# It copies the built app to .build/installer/premium/dmg-staging and signs it with the
# Developer ID Application identity (scripts/lib/sign-app.sh), builds a read-write image with
# the app, a link to /Applications and the background, lays out the window with Finder,
# compresses the image and signs it with the same identity. It does not rebuild the app and
# does not notarize the image.
#
# The window layout needs Finder automation in a logged-in session. When it is refused or
# there is no session, the image still works, with Finder's plain window; the script says so.
#
# It never touches ~/.aviary, the preview data or the installed apps.
#
# Usage, from the repository root, after `make app`: scripts/make-dmg.sh
set -euo pipefail

app_identity="${APPLE_SIGNING_IDENTITY:?make-dmg: set APPLE_SIGNING_IDENTITY to the name of your Developer ID Application certificate}"

repo="$PWD"
built="${AVIARY_BUILT:-$repo/.build/xcode/Build/Products/Debug/Aviary.app}"
out_dir="$repo/.build/installer/premium"
staging="$out_dir/dmg-staging"
art="$repo/packaging/dmg"
volname="Aviary"

# The window: content size in points, icon size, and the icon centres. They must match the
# tiles in packaging/dmg/background.svg.
win_w=660
win_h=400
icon_size=112
app_pos="260, 205"
apps_pos="510, 205"

say() { echo "make-dmg: $*"; }
fail() { echo "make-dmg: $*" >&2; exit 1; }

# shellcheck source=scripts/lib/sign-app.sh
. "$repo/scripts/lib/sign-app.sh"

[ -d "$built/Contents/MacOS" ] || fail "$built is missing. Run 'make app' first."
"$repo/scripts/check-injector.sh" "$built/Contents/Helpers/av-injector" || fail "the app is not packed"
for f in background.png background@2x.png; do
  [ -f "$art/$f" ] || fail "$art/$f is missing. See packaging/dmg/README.md."
done

free_gb=$(df -g / | awk 'NR == 2 { print $4 }')
if [ "${free_gb:-0}" -lt 10 ]; then
  fail "only ${free_gb} GB free on /; 10 GB are needed: the image takes about 1 GB, and 5 GB stay free."
fi

plist="$built/Contents/Info.plist"
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
commit=$(git rev-parse --short HEAD)
if git describe --tags --exact-match --match '[0-9]*.[0-9]*.[0-9]*' HEAD >/dev/null 2>&1; then
  dmg="$out_dir/Aviary-$version.dmg"
else
  dmg="$out_dir/Aviary-$version-$commit.dmg"
fi
rw="$staging/rw.dmg"

say "app $bundle_id $version, commit $commit"

device=""
cleanup() {
  if [ -n "$device" ]; then
    /usr/bin/hdiutil detach "$device" -quiet >/dev/null 2>&1 ||
      /usr/bin/hdiutil detach "$device" -force -quiet >/dev/null 2>&1 || true
    device=""
  fi
  rm -f "$rw"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

sign_app_copy "$built" "$staging" "$app_identity" "$bundle_id"
app="$staging/root/Aviary.app"

# The read-write image: the app's size and room for the background and Finder's files.
app_mb=$(du -sm "$app" | cut -f1)
size_mb=$((app_mb + app_mb / 5 + 40))
say "making a read-write image of ${size_mb} MB"
/usr/bin/hdiutil create -quiet -size "${size_mb}m" -fs HFS+ -volname "$volname" -ov "$rw"

# Attached where Finder can see it (no -nobrowse), so Finder can lay out its window.
attach_out=$(/usr/bin/hdiutil attach -readwrite -noverify -noautoopen "$rw")
device=$(echo "$attach_out" | awk '/Apple_HFS/ { print $1; exit }')
mount=$(echo "$attach_out" | awk -F'\t' '/Apple_HFS/ { print $NF; exit }')
[ -n "$device" ] && [ -d "$mount" ] || fail "could not attach $rw"
disk_name=$(basename "$mount")
say "attached $device at $mount"

/usr/bin/ditto "$app" "$mount/Aviary.app"
ln -s /Applications "$mount/Applications"
mkdir "$mount/.background"
/usr/bin/tiffutil -cathidpicheck "$art/background.png" "$art/background@2x.png" \
  -out "$mount/.background/background.tiff" >/dev/null 2>&1

# The window layout, through Finder. A watchdog stops it after 60 seconds, for example when
# macOS waits for someone to allow the automation.
layout() {
  /usr/bin/osascript <<EOF
tell application "Finder"
  -- Finder learns of a new disk a moment after it is mounted.
  repeat 20 times
    if exists disk "$disk_name" then exit repeat
    delay 0.5
  end repeat
  tell disk "$disk_name"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, $((200 + win_w)), $((120 + win_h))}
    set opts to the icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to $icon_size
    set text size of opts to 13
    set background picture of opts to file ".background:background.tiff"
    set position of item "Aviary.app" of container window to {$app_pos}
    set position of item "Applications" of container window to {$apps_pos}
    close
    open
    update without registering applications
    delay 2
    close
  end tell
end tell
EOF
}

laid_out=no
if [ -z "${SSH_CONNECTION:-}" ] && /bin/launchctl print "gui/$(id -u)" >/dev/null 2>&1; then
  say "laying out the window with Finder"
  layout >"$staging/layout.log" 2>&1 &
  layout_pid=$!
  waited=0
  while kill -0 "$layout_pid" 2>/dev/null && [ "$waited" -lt 60 ]; do
    sleep 1
    waited=$((waited + 1))
  done
  if kill -0 "$layout_pid" 2>/dev/null; then
    kill "$layout_pid" 2>/dev/null || true
    wait "$layout_pid" 2>/dev/null || true
    say "Finder did not answer within 60 seconds (automation not allowed yet?)."
  elif wait "$layout_pid"; then
    laid_out=yes
  else
    say "Finder refused the layout: $(tr '\n' ' ' <"$staging/layout.log")"
  fi
else
  say "no logged-in GUI session; Finder cannot lay out the window."
fi
if [ "$laid_out" = no ]; then
  say "the image keeps Finder's plain window. To get the designed window, allow the"
  say "terminal to control Finder (System Settings, Privacy and Security, Automation) and rerun."
else
  # Finder writes .DS_Store a moment after the window closes.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ -f "$mount/.DS_Store" ] && break
    sleep 1
  done
  [ -f "$mount/.DS_Store" ] || say "Finder wrote no .DS_Store; the layout may be missing."
fi

# The volume icon, after the layout: Finder resets the flag when it writes its files.
icns="$app/Contents/Resources/AppIcon.icns"
if [ -f "$icns" ]; then
  cp "$icns" "$mount/.VolumeIcon.icns"
  # The "has custom icon" flag of the volume (kHasCustomIcon in the Finder flags).
  /usr/bin/xattr -wx com.apple.FinderInfo \
    "0000000000000000040000000000000000000000000000000000000000000000" "$mount"
fi

chmod -Rf go-w "$mount" 2>/dev/null || true
sync
/usr/bin/hdiutil detach "$device" -quiet || /usr/bin/hdiutil detach "$device" -force -quiet
device=""

say "compressing"
rm -f "$dmg"
/usr/bin/hdiutil convert -quiet "$rw" -format UDZO -imagekey zlib-level=9 -o "$dmg"
rm -f "$rw"

say "signing the image"
sign_app_codesign --force --sign "$app_identity" --timestamp "$dmg"

say "checking the image"
/usr/bin/codesign --verify --verbose "$dmg"
/usr/bin/hdiutil verify -quiet "$dmg"

# Gatekeeper's view. Before notarization it says the image is not notarized; that is
# expected and does not fail this script.
say "Gatekeeper assessment of the image (not notarized yet is expected):"
/usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg" 2>&1 || true

rm -rf "$staging"
say "image $dmg ($(du -h "$dmg" | cut -f1))"
