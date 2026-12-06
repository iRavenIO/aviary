#!/bin/bash
# Removes every installed copy of Aviary with what it left, then builds the disk image and
# opens it, so the owner starts from a clean install.
#
# Removed (each only when it exists):
#   - the processes that run from /Applications/Aviary.app or ~/Applications/Aviary.app;
#   - the daemon's launchd jobs (labels com.iraven.aviary.*) of this user;
#   - both app bundles, when their bundle id is com.iraven.aviary;
#   - the preview's data: ~/.aviary-preview and ~/Library/Application Support/Aviary Preview;
#   - caches, preferences, saved state, logs, HTTP storage and WebKit data named exactly
#     com.iraven.aviary (or Aviary Preview);
#   - the shims in ~/.aviary/bin that run an Aviary.app command, and the marked block
#     (# >>> aviary >>>) in the shell startup files (each file is backed up first).
# With --all also ~/.aviary, ~/Library/Application Support/Aviary and the Keychain items whose
# service starts with com.iraven.aviary.credential. (the only service names Aviary writes).
#
# It never calls sudo. When a step needs it, it prints the exact command and stops or goes on
# as the step says. It never touches another app.
#
# Usage, from the repository root: scripts/clean-reinstall.sh [--all] [--yes] [--dry-run]
set -euo pipefail

bundle_id="com.iraven.aviary"
user_app="$HOME/Applications/Aviary.app"
system_app="/Applications/Aviary.app"
config_preview="$HOME/.aviary-preview"
data_preview="$HOME/Library/Application Support/Aviary Preview"
config_real="$HOME/.aviary"
data_real="$HOME/Library/Application Support/Aviary"
keychain_prefix="com.iraven.aviary.credential."
receipt_id="$bundle_id.pkg"
repo="$(cd "$(dirname "$0")/.." && pwd)"
built="${AVIARY_BUILT:-$repo/.build/xcode/Build/Products/Debug/Aviary.app}"
out_dir="$repo/.build/installer/premium"

say() { echo "clean-reinstall: $*"; }
fail() { echo "clean-reinstall: $*" >&2; exit 1; }
usage() { echo "usage: scripts/clean-reinstall.sh [--all] [--yes] [--dry-run]" >&2; exit 64; }

all=no
yes=no
dry=no
for arg in "$@"; do
  case "$arg" in
    --all) all=yes ;;
    --yes) yes=yes ;;
    --dry-run) dry=yes ;;
    *) usage ;;
  esac
done

[ "$(id -u)" -ne 0 ] || fail "refusing to run as root. Run it as yourself."
[ -n "${HOME:-}" ] && [ "$HOME" != "/" ] && [ -d "$HOME" ] || fail "HOME is not a usable folder."

# The fixed list: the only paths this script may remove.
allowed=(
  "$user_app" "$system_app" "$config_preview" "$data_preview"
  "$HOME/Library/Caches/$bundle_id"
  "$HOME/Library/Preferences/$bundle_id.plist"
  "$HOME/Library/Saved Application State/$bundle_id.savedState"
  "$HOME/Library/Logs/$bundle_id"
  "$HOME/Library/Logs/Aviary Preview"
  "$HOME/Library/HTTPStorages/$bundle_id"
  "$HOME/Library/HTTPStorages/$bundle_id.binarycookies"
  "$HOME/Library/WebKit/$bundle_id"
)
if [ "$all" = yes ]; then
  allowed+=("$config_real" "$data_real")
fi

is_allowed() {
  local path="$1" item
  case "$path" in
    "$system_app") ;;
    "$HOME"/?*) ;;
    *) return 1 ;;
  esac
  [ "$path" != "$HOME" ] && [ "$path" != "$HOME/" ] || return 1
  case "$path" in *"/../"* | *"/./"* | *"/.." | *"/.") return 1 ;; esac
  for item in "${allowed[@]}"; do
    [ "$path" = "$item" ] && return 0
  done
  return 1
}

# Removes one path from the fixed list. In a dry run it only says so.
remove_path() {
  local path="$1"
  is_allowed "$path" || fail "refusing to remove $path: it is not on the fixed list."
  [ -e "$path" ] || [ -L "$path" ] || return 0
  if [ "$dry" = yes ]; then
    say "would remove $path"
    return 0
  fi
  rm -rf -- "$path"
  say "removed $path"
}

bundle_id_of() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null || true; }

# Processes whose command line starts with one of the two bundles. Prints "pid args" lines.
bundle_processes() {
  local pid args app
  while read -r pid args; do
    for app in "$user_app" "$system_app"; do
      case "$args" in "$app/Contents/"*) echo "$pid $args" ;; esac
    done
  done < <(ps -axww -o pid=,args=)
}

# The launchd jobs of this user whose label starts with com.iraven.aviary. (not the app itself,
# which launchd lists as application.com.iraven.aviary.*).
aviary_jobs() {
  launchctl list 2>/dev/null | awk 'NR > 1 { print $3 }' | grep -E '^com\.iraven\.aviary\.' || true
}

# The shims in ~/.aviary/bin that run a command inside an Aviary.app (ShimInstaller's form).
aviary_shims() {
  local file
  [ -d "$config_real/bin" ] || return 0
  for file in "$config_real/bin"/*; do
    [ -f "$file" ] || continue
    if [ "$(head -n 1 "$file")" = "#!/bin/sh" ] \
      && grep -Eq '^exec "[^"]*/Aviary\.app/Contents/Helpers/aviary" ' "$file" \
      && [ "$(wc -l < "$file" | tr -d ' ')" = 2 ]; then
      echo "$file"
    fi
  done
}

startup_files=("$HOME/.zshrc" "$HOME/.bash_profile" "$HOME/.config/fish/config.fish")
open_marker="# >>> aviary >>>"
close_marker="# <<< aviary <<<"
has_block() { [ -f "$1" ] && [ "$(grep -cxF "$open_marker" "$1")" = 1 ] && [ "$(grep -cxF "$close_marker" "$1")" = 1 ]; }

# Keychain items of Aviary's own service names, as "service<TAB>account" lines. Reads
# attributes only, never a secret.
keychain_items() {
  security dump-keychain 2>/dev/null | awk -v prefix="$keychain_prefix" '
    /^keychain: / { if (svc != "" && cls == "genp") print svc "\t" acct; svc = ""; acct = ""; cls = "" }
    /^class: / { cls = $2; gsub(/"/, "", cls) }
    /"svce"<blob>="/ { s = $0; sub(/.*"svce"<blob>="/, "", s); sub(/"$/, "", s); svc = s }
    /"acct"<blob>="/ { a = $0; sub(/.*"acct"<blob>="/, "", a); sub(/"$/, "", a); acct = a }
    END { if (svc != "" && cls == "genp") print svc "\t" acct }
  ' | while IFS=$'\t' read -r svc acct; do
    case "$svc" in "$keychain_prefix"?*) printf '%s\t%s\n' "$svc" "$acct" ;; esac
  done
}

# ---- 1. The plan --------------------------------------------------------------------------
say "step 1: what this removes"
for app in "$user_app" "$system_app"; do
  [ -e "$app" ] || continue
  id=$(bundle_id_of "$app")
  if [ "$id" = "$bundle_id" ]; then
    say "  app $app"
  else
    say "  $app is another app ($id); it is left alone"
  fi
done
procs=$(bundle_processes)
[ -z "$procs" ] || printf '%s\n' "$procs" | while read -r pid args; do say "  process $pid: $args"; done
jobs=$(aviary_jobs)
[ -z "$jobs" ] || printf '%s\n' "$jobs" | while read -r label; do say "  launchd job gui/$(id -u)/$label"; done
for path in "${allowed[@]}"; do
  case "$path" in "$user_app" | "$system_app") continue ;; esac
  if [ -e "$path" ]; then say "  $path"; fi
done
shims=$(aviary_shims)
[ -z "$shims" ] || printf '%s\n' "$shims" | while read -r f; do say "  shim $f"; done
for f in "${startup_files[@]}"; do
  if has_block "$f"; then say "  the Aviary block in $f (a backup is kept)"; fi
done
if [ "$all" = yes ]; then
  count=$(keychain_items | grep -c . || true)
  say "  $count Keychain item(s) whose service starts with $keychain_prefix"
else
  for path in "$config_real" "$data_real"; do
    if [ -e "$path" ]; then say "  left: $path (use --all to remove it)"; fi
  done
  say "  left: the Keychain items of Aviary (use --all to remove them)"
fi

if [ "$dry" = yes ]; then
  say "dry run: nothing is removed."
elif [ "$yes" != yes ]; then
  printf 'clean-reinstall: type yes to remove all of the above: '
  read -r answer
  [ "$answer" = yes ] || fail "stopped; nothing was removed."
fi

# ---- 2. Quit the app and end its processes ------------------------------------------------
say "step 2: quit Aviary and end the processes of both copies"
if [ "$dry" = no ]; then
  /usr/bin/osascript -e "if application id \"$bundle_id\" is running then tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
  # The app boots its daemon out when it quits; give it time.
  for _ in $(seq 1 20); do
    [ -z "$(bundle_processes)" ] && break
    sleep 0.5
  done
  procs=$(bundle_processes)
  if [ -n "$procs" ]; then
    printf '%s\n' "$procs" | while read -r pid _; do kill -TERM "$pid" 2>/dev/null || true; done
    for _ in $(seq 1 20); do
      [ -z "$(bundle_processes)" ] && break
      sleep 0.5
    done
    procs=$(bundle_processes)
    if [ -n "$procs" ]; then
      printf '%s\n' "$procs" | while read -r pid args; do
        say "  ending $pid with KILL: $args"
        kill -KILL "$pid" 2>/dev/null || true
      done
    fi
  fi
  [ -z "$(bundle_processes)" ] || fail "some processes of Aviary still run. End them, then run this again."
fi

# ---- 3. The daemon's launchd jobs ---------------------------------------------------------
say "step 3: remove the daemon's launchd jobs"
for label in $(aviary_jobs); do
  if [ "$dry" = yes ]; then
    say "  would run: launchctl bootout gui/$(id -u)/$label"
  else
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    say "  booted out $label"
  fi
done
# Aviary writes no file in ~/Library/LaunchAgents: the preview's plist lives in
# ~/.aviary-preview and the login item plist inside the app bundle.
say "  the login item record of System Settings is reset only by sudo sfltool resetbtm, which resets every app; this script does not do that."

# ---- 4. The app bundles -------------------------------------------------------------------
say "step 4: remove the app bundles"
for app in "$user_app" "$system_app"; do
  [ -e "$app" ] || continue
  [ "$(bundle_id_of "$app")" = "$bundle_id" ] || continue
  if [ "$app" = "$system_app" ] && [ -n "$(find "$app" ! -user "$(id -un)" -print -quit 2>/dev/null)" ]; then
    if [ "$dry" = yes ]; then
      say "  $app belongs to root; the owner must run: sudo rm -rf /Applications/Aviary.app"
      continue
    fi
    say "  $app belongs to root (the package installed it). Run this, then run this script again:"
    echo "sudo rm -rf /Applications/Aviary.app"
    exit 1
  fi
  remove_path "$app"
done
if /usr/sbin/pkgutil --pkg-info "$receipt_id" >/dev/null 2>&1; then
  say "  the package receipt $receipt_id needs sudo to forget. Run: sudo pkgutil --forget $receipt_id"
fi

# ---- 5. Data, caches, shims ---------------------------------------------------------------
say "step 5: remove the data, caches, preferences, logs and shims"
if [ "$dry" = no ]; then
  /usr/bin/defaults delete "$bundle_id" >/dev/null 2>&1 || true
fi
for path in "${allowed[@]}"; do
  case "$path" in "$user_app" | "$system_app") continue ;; esac
  remove_path "$path"
done
while IFS= read -r f; do
  [ -n "$f" ] || continue
  if [ "$dry" = yes ]; then say "  would remove shim $f"; else rm -f -- "$f"; say "  removed shim $f"; fi
done < <(aviary_shims)
stamp=$(date +%Y%m%d-%H%M%S)
for f in "${startup_files[@]}"; do
  has_block "$f" || continue
  if [ "$dry" = yes ]; then
    say "  would remove the Aviary block from $f"
    continue
  fi
  cp -p "$f" "$f.aviary-backup-$stamp"
  awk -v open="$open_marker" -v close="$close_marker" '
    $0 == open { skip = 1; next }
    $0 == close && skip { skip = 0; next }
    !skip { print }
  ' "$f.aviary-backup-$stamp" > "$f.aviary-tmp-$stamp"
  cat "$f.aviary-tmp-$stamp" > "$f"
  rm -f "$f.aviary-tmp-$stamp"
  say "  removed the Aviary block from $f (backup: $f.aviary-backup-$stamp)"
done
if [ "$all" = no ]; then
  for path in "$config_real" "$data_real"; do
    if [ -e "$path" ]; then say "  left $path (use --all to remove it)"; fi
  done
fi

# ---- 6. Keychain --------------------------------------------------------------------------
say "step 6: Keychain"
if [ "$all" = yes ]; then
  removed=0
  while IFS=$'\t' read -r svc acct; do
    [ -n "$svc" ] || continue
    if [ "$dry" = yes ]; then
      removed=$((removed + 1))
      continue
    fi
    if security delete-generic-password -s "$svc" -a "$acct" >/dev/null 2>&1; then
      removed=$((removed + 1))
    fi
  done < <(keychain_items)
  if [ "$dry" = yes ]; then say "  would remove $removed item(s)"; else say "  removed $removed item(s)"; fi
else
  say "  left the Keychain items (use --all to remove them)"
fi

# ---- 7. Build, make the disk image, open it -----------------------------------------------
say "step 7: build the app when needed, make the disk image and open it"
cd "$repo"
need_build=no
if [ ! -f "$built/Contents/Info.plist" ]; then
  need_build=yes
elif [ -n "$(find apps daemon cli gateway guest -type f -newer "$built/Contents/Info.plist" -print -quit 2>/dev/null)" ]; then
  need_build=yes
fi
if [ "$dry" = yes ]; then
  say "  would run: $([ "$need_build" = yes ] && echo "make app, then ")scripts/make-dmg.sh, then open the newest .dmg in $out_dir"
  say "dry run done; nothing was removed."
  exit 0
fi
[ "$need_build" = no ] || make app
scripts/make-dmg.sh
# shellcheck disable=SC2012 # the names are Aviary-<version>[-<commit>].dmg
dmg=$(ls -t "$out_dir"/Aviary-*.dmg 2>/dev/null | head -n 1 || true)
[ -n "$dmg" ] || fail "no disk image in $out_dir"
/usr/bin/open "$dmg"
say "Drag Aviary to Applications, then open it from there."
