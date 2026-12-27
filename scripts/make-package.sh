#!/bin/bash
# Makes a signed installer package of the built app, in the form a person downloads.
#
# It copies the built app to .build/installer/premium/staging, signs every binary inside it
# with the Developer ID Application identity (hardened runtime, secure timestamp), the app
# last, then builds a component package that installs Aviary.app into /Applications and signs
# it with the Developer ID Installer identity. It does not rebuild the app and does not
# notarize it (scripts/notarize-package.sh does that).
#
# A component package cannot install into ~/Applications, so the package installs into
# /Applications. Installer asks for an administrator password there, as for any such package.
# scripts/reinstall-from-package.sh removes the old copy in ~/Applications first.
#
# Signing uses the login Keychain. It never touches ~/.aviary, the preview data or the
# installed apps.
#
# Usage, from the repository root, after `make app`: scripts/make-package.sh
set -euo pipefail

app_identity="${APPLE_SIGNING_IDENTITY:?make-package: set APPLE_SIGNING_IDENTITY to the name of your Developer ID Application certificate}"
installer_identity="${APPLE_INSTALLER_IDENTITY:?make-package: set APPLE_INSTALLER_IDENTITY to the name of your Developer ID Installer certificate}"

built="${AVIARY_BUILT:-$PWD/.build/xcode/Build/Products/Debug/Aviary.app}"
out_dir="$PWD/.build/installer/premium"
staging="$out_dir/staging"
root="$staging/root"
app="$root/Aviary.app"
work="$staging/work"

say() { echo "make-package: $*"; }
fail() { echo "make-package: $*" >&2; exit 1; }

[ -d "$built/Contents/MacOS" ] || fail "$built is missing. Run 'make app' first."
scripts/check-injector.sh "$built/Contents/Helpers/av-injector" || fail "the app is not packed"

free_gb=$(df -g / | awk 'NR == 2 { print $4 }')
if [ "${free_gb:-0}" -lt 10 ]; then
  fail "only ${free_gb} GB free on /; 10 GB are needed: the image takes about 1 GB, and 5 GB stay free."
fi

plist="$built/Contents/Info.plist"
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
build_number=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" 2>/dev/null || echo "$version")
commit=$(git rev-parse --short HEAD)
pkg="$out_dir/Aviary-$version-$commit.pkg"

say "app $bundle_id $version ($build_number), commit $commit"

# A fresh copy, without the extended attributes that codesign refuses.
rm -rf "$staging"
mkdir -p "$root" "$work"
/usr/bin/ditto --norsrc --noextattr "$built" "$app"
/usr/bin/xattr -cr "$app"

# Writes the entitlements a binary has now to $2, without get-task-allow: that one lets a
# debugger attach, and Apple's notary service refuses a build that has it.
# Prints "yes" when the file holds any entitlement, "no" when it is empty.
entitlements_of() {
  local bin="$1" dest="$2"
  if ! /usr/bin/codesign -d --entitlements - --xml "$bin" >"$dest" 2>/dev/null || [ ! -s "$dest" ]; then
    echo no
    return
  fi
  # PlistBuddy, not plutil: plutil reads the dots of the key as a key path and removes nothing.
  /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.get-task-allow' "$dest" >/dev/null 2>&1 || true
  if grep -q 'get-task-allow' "$dest"; then
    fail "could not remove get-task-allow from the entitlements of $bin"
  fi
  if grep -q '<key>' "$dest"; then
    echo yes
  else
    echo no
  fi
}

# The identifier a binary has now, when it is a real one. The Go helpers carry an ad hoc
# name with a hash in it; they get com.iraven.aviary.<file name> instead.
identifier_of() {
  local bin="$1" name current
  name=$(basename "$bin")
  current=$(/usr/bin/codesign -dv "$bin" 2>&1 | sed -n 's/^Identifier=//p')
  case "$current" in
    com.iraven.aviary*) echo "$current" ;;
    *) echo "$bundle_id.$name" ;;
  esac
}

sign() {
  local path="$1" ident="$2" ents
  ents="$work/$(echo "$path" | shasum | cut -c1-12).plist"
  local args=(--force --sign "$app_identity" --options runtime --timestamp --identifier "$ident")
  local has
  has=$(entitlements_of "$path" "$ents") || exit 1
  case "$has" in
    yes) args+=(--entitlements "$ents") ;;
    no) ;;
    *) fail "could not read the entitlements of $path" ;;
  esac
  say "signing ${path#"$root"/} as $ident"
  /usr/bin/codesign "${args[@]}" "$path"
}

# Inside out: every Mach-O file except the app's main program first, then the app itself.
main_exec="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
while IFS= read -r -d '' file; do
  [ "$file" = "$main_exec" ] && continue
  if /usr/bin/file -b "$file" | grep -q '^Mach-O'; then
    sign "$file" "$(identifier_of "$file")"
  fi
done < <(find "$app/Contents" -type f -print0 | sort -z -r)
sign "$app" "$bundle_id"

say "checking the app signature"
/usr/bin/codesign --verify --strict --deep --verbose=2 "$app"

# The package. BundleIsRelocatable is off, so Installer always writes /Applications/Aviary.app
# and never "upgrades" another copy with the same identifier somewhere else (for example the
# build in .build/xcode).
component_plist="$work/component.plist"
/usr/bin/pkgbuild --analyze --root "$root" "$component_plist" >/dev/null
i=0
while /usr/bin/plutil -extract "$i.RootRelativeBundlePath" raw "$component_plist" >/dev/null 2>&1; do
  /usr/bin/plutil -replace "$i.BundleIsRelocatable" -bool NO "$component_plist"
  i=$((i + 1))
done
[ "$i" -gt 0 ] || fail "pkgbuild found no bundle in $root"

rm -f "$pkg"
/usr/bin/pkgbuild \
  --root "$root" \
  --component-plist "$component_plist" \
  --identifier "$bundle_id.pkg" \
  --version "$version" \
  --install-location /Applications \
  --sign "$installer_identity" \
  --timestamp \
  "$pkg"

say "checking the package signature"
/usr/sbin/pkgutil --check-signature "$pkg"

# Gatekeeper's view. Before notarization it says the build is not notarized; that is
# expected and does not fail this script.
say "Gatekeeper assessment of the app (not notarized yet is expected):"
/usr/sbin/spctl --assess --type execute --verbose=2 "$app" 2>&1 || true
say "Gatekeeper assessment of the package (not notarized yet is expected):"
/usr/sbin/spctl --assess --type install --verbose=2 "$pkg" 2>&1 || true

say "package $pkg ($(du -h "$pkg" | cut -f1))"
say "next: scripts/notarize-package.sh \"$pkg\", then"
say "      scripts/reinstall-from-package.sh [--fresh] \"$pkg\""
