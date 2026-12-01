#!/bin/bash
# Spike 2 prepare boot. Runs once from cloud-init on a clone of
# base-hvc0.raw; the host keeps the disk as base-s2.raw only when this
# script prints "S2 PREPARED".
#
# Installs nodejs, npm and git from Ubuntu's archive, replaces the image's
# default user with "agent" (uid 1000, no sudo), fills agent's npm cache
# from the test project's lockfile (making the lockfile once if the project
# has none) and powers off.
#
# Inputs from the seed: /opt/s2/package.json, optionally
# /opt/s2/package-lock.json. Output kept on the disk: the lockfile used, at
# /opt/s2/package-lock.json, and agent's cache in /home/agent/.npm.
set -u
export DEBIAN_FRONTEND=noninteractive

out() { echo "S2 $*"; }
prefix() { sed "s/^/S2 $1 /"; }
up() { cut -d' ' -f1 /proc/uptime; }
as_agent() { runuser -u agent -- env HOME=/home/agent USER=agent LOGNAME=agent PATH=/usr/local/bin:/usr/bin:/bin "$@"; }
LOGS=/var/log/s2
mkdir -p $LOGS
# logged LABEL CMD...: runs CMD with output to a log on the disk, prints the
# exit code, the time and the last lines.
logged() {
    local label=$1; shift
    local s e rc
    s=$EPOCHREALTIME
    "$@" > "$LOGS/$label.log" 2>&1
    rc=$?
    e=$EPOCHREALTIME
    out "PREP $label rc=$rc secs=$(awk -v s="$s" -v e="$e" 'BEGIN { printf "%.1f", e - s }')"
    tail -n 6 "$LOGS/$label.log" | prefix "PREP-$label"
    return $rc
}
give_up() {
    out "PREP FAILED at $1"
    rm -f /run/s2-health-pause
    sleep 6
    sync
    systemctl poweroff --force
    exit 1
}

out "PREP BEGIN uptime=$(up) kernel=$(uname -r)"
cat /proc/cmdline | prefix PREP-CMDLINE

# B15: no login prompt on the console, from now on in every boot.
systemctl mask serial-getty@hvc0.service 2>&1 | prefix PREP-GETTY
# Background apt jobs compete with this boot for the lock and, later, with the timings.
systemctl disable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer 2>&1 | prefix PREP-BACKGROUND

# The default user may hold uid 1000; spec 8.3 step 6 gives it to agent.
old=$(getent passwd 1000 | cut -d: -f1)
out "PREP uid-1000-before=${old:-none} gid-1000-before=$(getent group 1000 | cut -d: -f1)"
if [ -n "$old" ] && [ "$old" != agent ]; then
    pkill -KILL -u "$old" 2>/dev/null
    userdel -r "$old" 2>&1 | prefix PREP-USERDEL
    rm -f /etc/sudoers.d/90-cloud-init-users
fi
oldgroup=$(getent group 1000 | cut -d: -f1)
if [ -n "$oldgroup" ] && [ "$oldgroup" != agent ]; then
    groupdel "$oldgroup" 2>&1 | prefix PREP-GROUPDEL
fi
if ! id agent > /dev/null 2>&1; then
    useradd -m -u 1000 -U -s /bin/bash agent 2>&1 | prefix PREP-USERADD
fi
id agent | prefix PREP-AGENT
getent passwd | awk -F: '$3 >= 1000 && $3 < 65534' | prefix PREP-USERS
out "PREP agent-sudo: $(sudo -l -U agent 2>&1 | tail -1)"
id agent > /dev/null 2>&1 || give_up useradd

# Packages. The health loop pauses while apt replaces files it checks.
touch /run/s2-health-pause
logged apt-update apt-get -o DPkg::Lock::Timeout=600 update || give_up apt-update
logged apt-install apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends nodejs npm git || give_up apt-install
grep -E '^(Need to get|After this operation)' "$LOGS/apt-install.log" | prefix PREP-APT-SIZE
rm -f /run/s2-health-pause
out "PREP VERSIONS node=$(node -v 2>&1) npm=$(npm -v 2>&1) git=$(git --version 2>&1) python=$(python3 -V 2>&1)"
dpkg-query -W -f '${Package} ${Version}\n' nodejs npm git 2>&1 | prefix PREP-PKG

# agent's npm cache, filled through the network from the lockfile.
FILL=/home/agent/s2-fill
install -d -o agent -g agent $FILL
cp /opt/s2/package.json $FILL/
[ -d /opt/s2/members ] && cp -R /opt/s2/members/. $FILL/
[ -f /opt/s2/package-lock.json ] && cp /opt/s2/package-lock.json $FILL/
chown -R agent:agent $FILL
as_agent npm config set fund false
as_agent npm config set audit false
as_agent npm config set update-notifier false
if [ -f $FILL/package-lock.json ]; then
    out "PREP lockfile from the project"
else
    out "PREP lockfile: the project has none; making one now"
    logged npm-lock as_agent bash -c "cd $FILL && npm install --package-lock-only --ignore-scripts --package-lock=true" || give_up npm-lock
    cp $FILL/package-lock.json /opt/s2/package-lock.json
fi
out "PREP lockfile sha256=$(sha256sum < /opt/s2/package-lock.json | cut -d' ' -f1) package.json sha256=$(sha256sum < /opt/s2/package.json | cut -d' ' -f1)"
chmod 0644 /opt/s2/package.json /opt/s2/package-lock.json

logged npm-fill as_agent bash -c "cd $FILL && npm ci --ignore-scripts --no-audit --no-fund --package-lock=true" || give_up npm-fill
out "PREP node_modules after fill: $(du -sh $FILL/node_modules | cut -f1), $(find $FILL/node_modules -type f | wc -l) files"
rm -rf $FILL/node_modules
# The timed runs use --offline; check here that the cache is complete.
logged npm-offline-check as_agent bash -c "cd $FILL && npm ci --offline --ignore-scripts --no-audit --no-fund --package-lock=true" || give_up npm-offline-check
rm -rf $FILL/node_modules
logged npm-cache-verify as_agent npm cache verify
out "PREP npm cache size: $(du -sh /home/agent/.npm | cut -f1)"

apt-get clean
df -h / | prefix PREP-ROOTFS
out "PREPARED uptime=$(up)"
sleep 6
sync
systemctl poweroff --force
