#!/bin/bash
# Spike 2 measurement boot. Runs once from cloud-init as root and prints to
# the console. Result lines start with "S2 "; lines starting "S2 HOST " ask
# the launcher on the Mac to act on the share (README.md lists the verbs).
# Commands the brief runs as agent run as agent through runuser; only
# mounting, dropping the page cache and the root-owned file of check 1 run
# as root.
#
# Order: mount, pass 1 with check 1, git status timings, edit visibility,
# checks 2 to 6, npm ci timings, summary, power off.
set -u
. /etc/s2.env
RUNS=${S2_RUNS:-3}
EDIT_RUNS=${S2_EDIT_RUNS:-5}
NPM_FLAGS=${S2_NPM_FLAGS:---offline --ignore-scripts --no-audit --no-fund --package-lock=true}
PROJ=$S2_PROJ                                   # the project's absolute path on the Mac
REL=workspace                                   # the same folder, relative to the share root
LOCAL=/home/agent/s2-local/$(basename "$PROJ")  # a copy on the VM's own disk
VMLOCAL=/var/lib/aviary/local                   # VM-local folders (spec 9.4, 14.5 step 2)
CK=$PROJ/s2-check
TIMES=/var/tmp/s2-times.txt
LOGS=/var/tmp/s2-logs
mkdir -p $LOGS
: > $TIMES

out() { echo "S2 $*"; }
prefix() { sed "s/^/S2 $1 /"; }
up() { cut -d' ' -f1 /proc/uptime; }
gns() { local t=$EPOCHREALTIME; echo "${t/./}000"; }
host() { local verb=$1 id=$2; shift 2; echo "S2 HOST $verb $id $(gns) $*"; }
as_agent() { runuser -u agent -- env HOME=/home/agent USER=agent LOGNAME=agent PATH=/usr/local/bin:/usr/bin:/bin "$@"; }
in_dir() { local dir=$1; shift; as_agent bash -c 'cd "$1" || exit 99; shift; exec "$@"' _ "$dir" "$@"; }
drop_caches() { sync; echo 3 > /proc/sys/vm/drop_caches; }
secs_since() { awk -v s="$1" -v e="$EPOCHREALTIME" 'BEGIN { printf "%.3f", e - s }'; }
owner() { stat -c '%u:%g %a' "$1" 2>&1; }

# timed LABEL RUN DIR CMD...: runs CMD as agent in DIR; one S2 TIME line.
LAST_RC=0
timed() {
    local label=$1 run=$2 dir=$3; shift 3
    local log=$LOGS/$label-$run.log s secs
    s=$EPOCHREALTIME
    in_dir "$dir" "$@" > "$log" 2>&1
    LAST_RC=$?
    secs=$(secs_since "$s")
    echo "$label $secs $LAST_RC" >> $TIMES
    out "TIME $label run=$run secs=$secs rc=$LAST_RC"
    [ $LAST_RC = 0 ] || tail -n 8 "$log" | prefix "TIME-ERR $label run=$run"
}

# Median and range of the successful runs of each label.
summary() {
    local label failed
    for label in $(awk '!seen[$1]++ { print $1 }' $TIMES); do
        failed=$(awk -v l="$label" '$1 == l && $3 != 0' $TIMES | wc -l)
        awk -v l="$label" '$1 == l && $3 == 0 { print $2 }' $TIMES | sort -n | awk -v l="$label" -v f="$failed" '
            { v[NR] = $1; list = list " " $1 }
            END {
                if (NR == 0) { printf "S2 SUMMARY %s ok=0 failed=%d\n", l, f; exit }
                m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
                printf "S2 SUMMARY %s ok=%d failed=%d median=%.3f min=%.3f max=%.3f raw=%s\n", l, NR, f, m, v[1], v[NR], list
            }'
    done
}

finish() {
    out "END uptime=$(up) load=$(cut -d' ' -f1-3 /proc/loadavg)"
    df -h / | prefix ROOTFS-END
    summary
    out "DONE"
    sleep 6
    sync
    systemctl poweroff --force
    exit 0
}

# ---------------------------------------------------------------- setup
out "BEGIN uptime=$(up) kernel=$(uname -r)"
# The guest clock must not be stepped during the edit timings.
systemctl stop systemd-timesyncd.service 2>&1 | prefix SETUP-TIMESYNC
systemctl stop apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service 2>/dev/null
out "SETTINGS runs=$RUNS edit_runs=$EDIT_RUNS npm_flags='$NPM_FLAGS' project=$PROJ"
out "VERSIONS node=$(node -v 2>&1) npm=$(as_agent npm -v 2>&1) git=$(git --version 2>&1) python=$(python3 -V 2>&1)"
out "GUEST nproc=$(nproc) mem=$(awk '/MemTotal/ { print $2 " kB" }' /proc/meminfo) load=$(cut -d' ' -f1-3 /proc/loadavg)"
cat /proc/cmdline | prefix CMDLINE
getent passwd | awk -F: '$3 >= 1000 && $3 < 65534' | prefix USERS
id agent | prefix AGENT
df -h / | prefix ROOTFS

# ---------------------------------------------------------------- mount (spec 14.5 step 1)
mkdir -p /mnt/share
mount -t virtiofs share /mnt/share 2>&1 | prefix MOUNT
rc=${PIPESTATUS[0]}
out "MOUNT virtiofs rc=$rc"
grep ' /mnt/share ' /proc/mounts | prefix MOUNT-OPTS
[ $rc = 0 ] || { out "PASS1 FAIL: the share did not mount"; finish; }
ls -lan /mnt/share | prefix SHARE-ROOT
mkdir -p "$PROJ"
mount --bind /mnt/share/workspace "$PROJ" 2>&1 | prefix MOUNT-BIND
rc=${PIPESTATUS[0]}
out "MOUNT bind workspace onto $PROJ rc=$rc"
[ $rc = 0 ] || { out "PASS1 FAIL: the bind mount failed"; finish; }

# ---------------------------------------------------------------- check 1 and pass 1
stat -c '%u:%g %a %F %n' /mnt/share /mnt/share/workspace "$PROJ" "$PROJ/package.json" "$PROJ/.git" "$PROJ/.git/HEAD" 2>&1 | prefix CHECK1-GUEST-VIEW
out "CHECK1 owners seen in the guest, top two levels: $(find "$PROJ" -maxdepth 2 -printf '%u:%g\n' 2>/dev/null | sort | uniq -c | tr -s ' \n' ' ')"
out "CHECK1 modes seen in the guest, top two levels: $(find "$PROJ" -maxdepth 2 -type f -printf '%m\n' 2>/dev/null | sort | uniq -c | tr -s ' \n' ' ')"

in_dir "$PROJ" head -c 40 package.json > /dev/null 2>&1
read_rc=$?
as_agent mkdir -p "$CK" 2>&1 | prefix CHECK1-MKDIR
write_rc=${PIPESTATUS[0]}
out "CHECK1 agent read rc=$read_rc, mkdir rc=$write_rc"
as_agent sh -c 'printf "#!/bin/sh\necho ran\n" > "$1"' _ "$CK/own-file" 2>&1 | prefix CHECK1-CREATE
create_rc=${PIPESTATUS[0]}
out "CHECK1 create rc=$create_rc guest-view=$(owner "$CK/own-file")"
as_agent chmod +x "$CK/own-file" 2>&1 | prefix CHECK1-CHMOD
out "CHECK1 chmod+x rc=${PIPESTATUS[0]} guest-view=$(owner "$CK/own-file")"
ran=$(as_agent "$CK/own-file" 2>&1)
rc=$?
out "CHECK1 run it: rc=$rc output: $(echo "$ran" | head -2 | tr '\n' ' ')"
host stat check1-own "$REL/s2-check/own-file"
as_agent mv "$CK/own-file" "$CK/own-renamed" 2>&1 | prefix CHECK1-RENAME
out "CHECK1 rename rc=${PIPESTATUS[0]}"
as_agent touch "$CK/to-delete" && as_agent rm "$CK/to-delete" 2>&1 | prefix CHECK1-DELETE
out "CHECK1 delete rc=${PIPESTATUS[0]} gone=$([ -e "$CK/to-delete" ] && echo no || echo yes)"
# A file that came with the project (the guest shows it as root's): can agent change it in place,
# remove it, and replace it by rename?
as_agent sh -c 'echo "// s2" >> "$1"' _ "$PROJ/Makefile.js" 2>&1 | prefix CHECK1-EXISTING
out "CHECK1 existing file: append rc=${PIPESTATUS[0]} guest-view=$(owner "$PROJ/Makefile.js")"
as_agent sh -c 'cp "$1" "$1.s2tmp" && mv "$1.s2tmp" "$1"' _ "$PROJ/CHANGELOG.md" 2>&1 | prefix CHECK1-EXISTING
out "CHECK1 existing file: replace by rename rc=${PIPESTATUS[0]} guest-view=$(owner "$PROJ/CHANGELOG.md")"
as_agent rm "$PROJ/SUPPORT.md" 2>&1 | prefix CHECK1-EXISTING
out "CHECK1 existing file: delete rc=${PIPESTATUS[0]}"
as_agent sh -c 'echo x > "$1/docs/s2-new-in-existing-folder"' _ "$PROJ" 2>&1 | prefix CHECK1-EXISTING
out "CHECK1 existing folder: create inside rc=${PIPESTATUS[0]}"
root_err=$( { echo root > "$CK/root-file"; } 2>&1 )
rc=$?
out "CHECK1 root create rc=$rc guest-view=$(owner "$CK/root-file") $root_err"
host stat check1-root "$REL/s2-check/root-file"
as_agent mkdir "$CK/agent-dir" 2>&1 | prefix CHECK1-MKDIR2
host stat check1-dir "$REL/s2-check"
sleep 2

if [ $read_rc != 0 ] || [ $write_rc != 0 ] || [ $create_rc != 0 ]; then
    out "PASS1 FAIL: agent cannot read or write the project (read=$read_rc mkdir=$write_rc create=$create_rc)"
    finish
fi

# The lockfile the npm cache was filled from (made in the prepare boot if the project has none).
if [ -f "$PROJ/package-lock.json" ]; then
    out "LOCK the project has package-lock.json"
else
    as_agent cp /opt/s2/package-lock.json "$PROJ/package-lock.json"
    out "LOCK copied the prepare boot's lockfile into the workspace rc=$?"
fi
out "LOCK workspace=$(sha256sum < "$PROJ/package-lock.json" | cut -c1-16) prepared=$(sha256sum < /opt/s2/package-lock.json | cut -c1-16)"
out "PKG workspace=$(sha256sum < "$PROJ/package.json" | cut -c1-16) prepared=$(sha256sum < /opt/s2/package.json | cut -c1-16)"

# git in the workspace. The first status refreshes the index the Mac wrote.
timed git-first-share 1 "$PROJ" git status --porcelain
gitlog=$LOGS/git-first-share-1.log
if [ $LAST_RC != 0 ] && grep -q 'dubious ownership' $gitlog; then
    out "NOTE git refused the workspace for dubious ownership; adding safe.directory for agent and retrying"
    as_agent git config --global --add safe.directory "$PROJ"
    timed git-first-share 2 "$PROJ" git status --porcelain
    gitlog=$LOGS/git-first-share-2.log
fi
git_rc=$LAST_RC
out "PASS1 git status rc=$git_rc lines=$(wc -l < $gitlog) head=$(in_dir "$PROJ" git log -1 --format=%h 2>&1)"
head -n 5 $gitlog | prefix PASS1-GIT
if [ $git_rc = 0 ]; then
    out "PASS1 OK: agent reads, writes and runs git at $PROJ"
else
    out "PASS1 FAIL: git status failed in the workspace"
    finish
fi

# A copy of the workspace on the VM's own disk, for the disk-only cases.
as_agent mkdir -p /home/agent/s2-local
s=$EPOCHREALTIME
as_agent cp -a "$PROJ" /home/agent/s2-local/ 2>&1 | prefix COPY
out "COPY share to VM disk rc=${PIPESTATUS[0]} secs=$(secs_since "$s") files=$(find "$LOCAL" -type f | wc -l)"
timed git-first-vmdisk 1 "$LOCAL" git status --porcelain

# ---------------------------------------------------------------- git status timings
for where in share vmdisk; do
    dir=$PROJ
    [ $where = vmdisk ] && dir=$LOCAL
    for n in $(seq 1 "$RUNS"); do
        drop_caches
        timed git-cold-$where "$n" "$dir" git status --porcelain
    done
    in_dir "$dir" git status --porcelain > /dev/null 2>&1
    for n in $(seq 1 "$RUNS"); do
        timed git-warm-$where "$n" "$dir" git status --porcelain
    done
done

# ---------------------------------------------------------------- edit visibility
as_agent mkdir -p "$PROJ/s2-edit"
as_agent python3 /usr/local/bin/s2-edit.py sync 20
as_agent python3 /usr/local/bin/s2-edit.py m2g inplace "$EDIT_RUNS" "$PROJ/s2-edit" "$REL/s2-edit"
as_agent python3 /usr/local/bin/s2-edit.py m2g rename "$EDIT_RUNS" "$PROJ/s2-edit" "$REL/s2-edit"
as_agent python3 /usr/local/bin/s2-edit.py g2m close "$EDIT_RUNS" "$PROJ/s2-edit" "$REL/s2-edit"
as_agent python3 /usr/local/bin/s2-edit.py g2m fsync "$EDIT_RUNS" "$PROJ/s2-edit" "$REL/s2-edit"
as_agent python3 /usr/local/bin/s2-edit.py sync 20

# ---------------------------------------------------------------- check 2: symlinks (spec 9.13)
# run.sh placed three links in s2-host/ on the Mac before the boot.
for link in "$PROJ"/s2-host/link-*; do
    name=$(basename "$link")
    out "CHECK2 $name target=$(readlink "$link") guest-resolves-to=$(readlink -f "$link" 2>&1)"
    got=$(as_agent head -c 60 "$link" 2>&1)
    rc=$?
    out "CHECK2 $name read-as-agent: rc=$rc reads: $(echo "$got" | head -1)"
done
as_agent ln -s /etc/os-release "$CK/guest-link-abs" 2>&1 | prefix CHECK2-LN-ABS
out "CHECK2 guest-made absolute link rc=${PIPESTATUS[0]}"
as_agent ln -s ../package.json "$CK/guest-link-rel" 2>&1 | prefix CHECK2-LN-REL
out "CHECK2 guest-made relative link rc=${PIPESTATUS[0]} reads=$(as_agent head -c 20 "$CK/guest-link-rel" 2>&1 | head -1)"
host stat check2-guest-abs "$REL/s2-check/guest-link-abs"
host stat check2-guest-rel "$REL/s2-check/guest-link-rel"
host stat check2-host-links "$REL/s2-host"

# ---------------------------------------------------------------- check 3: hard links
as_agent sh -c 'echo one > "$1"' _ "$CK/hl-src"
as_agent ln "$CK/hl-src" "$CK/hl-link" 2>&1 | prefix CHECK3-LN
out "CHECK3 ln rc=${PIPESTATUS[0]}"
stat -c '%n nlink=%h ino=%i' "$CK/hl-src" "$CK/hl-link" 2>&1 | prefix CHECK3-GUEST
as_agent sh -c 'echo two >> "$1"' _ "$CK/hl-link" 2>&1
out "CHECK3 after appending through the link, the source reads: $(tr '\n' '|' < "$CK/hl-src")"
host stat check3-src "$REL/s2-check/hl-src"
host stat check3-link "$REL/s2-check/hl-link"

# ---------------------------------------------------------------- check 4: case
C4=$CK/case
as_agent mkdir -p "$C4"
as_agent sh -c 'echo lower > "$1/Readme"' _ "$C4" 2>&1 | prefix CHECK4-LOWER
out "CHECK4 create Readme rc=${PIPESTATUS[0]}"
as_agent sh -c 'echo upper > "$1/README"' _ "$C4" 2>&1 | prefix CHECK4-UPPER
out "CHECK4 create README rc=${PIPESTATUS[0]}"
as_agent bash -c 'set -C; echo exclusive > "$1/README.md"; echo exclusive > "$1/readme.MD"' _ "$C4" 2>&1 | prefix CHECK4-EXCL
out "CHECK4 exclusive create of README.md then readme.MD rc=${PIPESTATUS[0]}"
ls -lani "$C4" | prefix CHECK4-LS
out "CHECK4 Readme reads '$(cat "$C4/Readme" 2>&1)', README reads '$(cat "$C4/README" 2>&1)'"
host stat check4 "$REL/s2-check/case"

# ---------------------------------------------------------------- checks 5 and 6
as_agent python3 /usr/local/bin/s2-edit.py inotify "$CK" "$REL/s2-check"
as_agent python3 /usr/local/bin/s2-edit.py locks "$CK" "$REL/s2-check"
sleep 2

# ---------------------------------------------------------------- npm ci timings
# (a) all on the share
for n in $(seq 1 "$RUNS"); do
    as_agent rm -rf "$PROJ/node_modules"
    sync
    timed npm-a-share "$n" "$PROJ" npm ci $NPM_FLAGS
done
if [ -d "$PROJ/node_modules/.bin" ]; then
    out "CHECK2 npm .bin on the share: symlinks=$(find "$PROJ/node_modules/.bin" -maxdepth 1 -type l | wc -l) other=$(find "$PROJ/node_modules/.bin" -mindepth 1 -maxdepth 1 ! -type l | wc -l)"
    first=$(find "$PROJ/node_modules/.bin" -maxdepth 1 -type l | sort | head -1)
    [ -n "$first" ] && out "CHECK2 npm .bin sample $(basename "$first") -> $(readlink "$first") resolves=$([ -e "$first" ] && echo yes || echo no) runs: $(as_agent "$first" --version 2>&1 | head -1)"
    host stat check2-npm-bin "$REL/node_modules/.bin"
    sleep 3
else
    out "CHECK2 npm .bin on the share: missing"
fi
out "NPM node_modules on the share: $(du -sh "$PROJ/node_modules" 2>/dev/null | cut -f1), $(find "$PROJ/node_modules" -type f 2>/dev/null | wc -l) files"
# Keep this node_modules on the share, outside the workspace, for the Mac-side clone timings.
as_agent rm -rf /mnt/share/nm-sample
as_agent mv /mnt/share/workspace/node_modules /mnt/share/nm-sample 2>&1 | prefix NPM-KEEP
out "NPM kept a node_modules sample at share/nm-sample rc=${PIPESTATUS[0]}"

# (b) project on the share, node_modules bind-mounted from the VM's disk (spec 9.4)
mkdir -p $VMLOCAL/node_modules
chown agent:agent $VMLOCAL/node_modules
as_agent mkdir -p "$PROJ/node_modules"
mount --bind $VMLOCAL/node_modules "$PROJ/node_modules" 2>&1 | prefix MOUNT-NM
out "MOUNT node_modules from the VM disk rc=${PIPESTATUS[0]}"
for n in $(seq 1 "$RUNS"); do
    as_agent find "$PROJ/node_modules" -mindepth 1 -delete
    sync
    timed npm-b-bind "$n" "$PROJ" npm ci $NPM_FLAGS
done
umount "$PROJ/node_modules"
rm -rf $VMLOCAL/node_modules
as_agent rmdir "$PROJ/node_modules"

# (c) all on the VM's disk
for n in $(seq 1 "$RUNS"); do
    as_agent rm -rf "$LOCAL/node_modules"
    sync
    timed npm-c-vmdisk "$n" "$LOCAL" npm ci $NPM_FLAGS
done
rm -rf "$LOCAL/node_modules"

finish
