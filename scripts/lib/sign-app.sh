# shellcheck shell=bash
# Signs a copy of the built app for distribution. Source this file from a script that runs
# with `set -euo pipefail`; it defines functions only.
#
# sign_app_copy <built app> <staging folder> <identity> <bundle id>
#   Copies the built app to <staging>/root/Aviary.app without extended attributes, signs every
#   Mach-O file inside it with the identity (hardened runtime, secure timestamp), the app's
#   main program last as part of the app, and verifies the result. <staging>/work holds the
#   entitlement files. It removes <staging> first. Prints its steps with the caller's `say`.
#
# The logic is the one of scripts/make-package.sh (its copy, entitlements, identifiers and
# inside-out signing), so the package and the disk image sign the app the same way.

# Writes the entitlements a binary has now to $2, without get-task-allow: that one lets a
# debugger attach, and Apple's notary service refuses a build that has it.
# Prints "yes" when the file holds any entitlement, "no" when it is empty.
sign_app_entitlements_of() {
  local bin="$1" dest="$2"
  if ! /usr/bin/codesign -d --entitlements - --xml "$bin" >"$dest" 2>/dev/null || [ ! -s "$dest" ]; then
    echo no
    return
  fi
  # PlistBuddy, not plutil: plutil reads the dots of the key as a key path and removes nothing.
  /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.get-task-allow' "$dest" >/dev/null 2>&1 || true
  if grep -q 'get-task-allow' "$dest"; then
    echo "sign-app: could not remove get-task-allow from the entitlements of $bin" >&2
    exit 1
  fi
  if grep -q '<key>' "$dest"; then
    echo yes
  else
    echo no
  fi
}

# The identifier a binary has now, when it is a real one. The Go helpers carry an ad hoc
# name with a hash in it; they get <bundle id>.<file name> instead.
sign_app_identifier_of() {
  local bin="$1" bundle_id="$2" name current
  name=$(basename "$bin")
  current=$(/usr/bin/codesign -dv "$bin" 2>&1 | sed -n 's/^Identifier=//p')
  case "$current" in
    com.iraven.aviary*) echo "$current" ;;
    *) echo "$bundle_id.$name" ;;
  esac
}

# Runs codesign, and again when Apple's timestamp server did not answer. Any other failure, and the
# fifth one, stops the caller: nothing goes out without a secure timestamp.
sign_app_codesign() {
  local try out
  for try in 1 2 3 4 5; do
    if out=$(/usr/bin/codesign "$@" 2>&1); then return 0; fi
    echo "$out" >&2
    case "$out" in *timestamp*) ;; *) return 1 ;; esac
    [ "$try" = 5 ] || { say "Apple's timestamp server did not answer; trying again"; sleep 5; }
  done
  return 1
}

# sign_app_one <path> <identifier> <identity> <work folder> <root for messages>
sign_app_one() {
  local path="$1" ident="$2" identity="$3" work="$4" root="$5" ents
  ents="$work/$(echo "$path" | shasum | cut -c1-12).plist"
  local args=(--force --sign "$identity" --options runtime --timestamp --identifier "$ident")
  local has_ents
  has_ents=$(sign_app_entitlements_of "$path" "$ents") || exit 1
  if [ "$has_ents" = yes ]; then
    args+=(--entitlements "$ents")
  fi
  say "signing ${path#"$root"/} as $ident"
  sign_app_codesign "${args[@]}" "$path"
}

sign_app_copy() {
  local built="$1" staging="$2" identity="$3" bundle_id="$4"
  local root="$staging/root" work="$staging/work"
  local app="$root/Aviary.app" main_exec file

  # A fresh copy, without the extended attributes that codesign refuses.
  rm -rf "$staging"
  mkdir -p "$root" "$work"
  /usr/bin/ditto --norsrc --noextattr "$built" "$app"
  /usr/bin/xattr -cr "$app"

  # Inside out: every Mach-O file except the app's main program first, then the app itself.
  main_exec="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
  while IFS= read -r -d '' file; do
    [ "$file" = "$main_exec" ] && continue
    if /usr/bin/file -b "$file" | grep -q '^Mach-O'; then
      sign_app_one "$file" "$(sign_app_identifier_of "$file" "$bundle_id")" "$identity" "$work" "$root"
    fi
  done < <(find "$app/Contents" -type f -print0 | sort -z -r)
  sign_app_one "$app" "$bundle_id" "$identity" "$work" "$root"

  say "checking the app signature"
  /usr/bin/codesign --verify --strict --deep --verbose=2 "$app"
}
