#!/bin/bash
# The probe of the integration test images (plan task 20). It runs once at each boot of a VM
# booted from a test Golden Image and writes what it finds to the console, one fact per line:
#
#   aviary-it-probe: <key>=<value>
#
# The runner reads these lines from the console. Run VMs take no commands in M1, so the console
# is the only way out. Product images never carry this file.
set -u
exec >/dev/hvc0 2>&1
say() { echo "aviary-it-probe: $1"; }

PROJECT_PATH=""
if [ -r /etc/aviary-it/probe.env ]; then
  # shellcheck disable=SC1091
  . /etc/aviary-it/probe.env
fi

say "start"
say "machine-id=$(cat /etc/machine-id 2>/dev/null || echo none)"
say "boot-id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo none)"

# Linux lists a virtio file system device's tag in sysfs from 6.9 on. The kernel of Ubuntu
# 24.04 is older, so there the mount aviary-guest made is the evidence of the device.
device=no
virtiofs=no
for dev in /sys/bus/virtio/drivers/virtiofs/virtio*; do
  [ -e "$dev" ] || continue
  virtiofs=yes
  if [ -r "$dev/tag" ] && [ "$(tr -d '\0\n' <"$dev/tag")" = rosetta ]; then device=yes; fi
done

# aviary-guest registers Rosetta when it starts. Give it a minute when a device is there.
registered=no
for _ in $(seq 1 60); do
  if [ -e /proc/sys/fs/binfmt_misc/rosetta ]; then registered=yes; break; fi
  [ "$virtiofs" = yes ] || break
  sleep 1
done
if grep -q '^rosetta /media/rosetta virtiofs ' /proc/mounts; then device=yes; fi
say "rosetta-device=$device"
say "rosetta-registered=$registered"

if [ -x /usr/local/libexec/aviary-it-x86-hello ]; then
  if out=$(/usr/local/libexec/aviary-it-x86-hello 2>&1); then
    say "x86-64=ok:$out"
  else
    say "x86-64=failed:$?"
  fi
fi

if [ -x /usr/local/libexec/aviary-a1probe ]; then
  # A1: an unprivileged guest process must not open or serve a channel.
  setpriv --reuid=nobody --regid=nogroup --clear-groups /usr/local/libexec/aviary-a1probe \
    2>&1 | sed 's/^/aviary-it-probe: a1-line=/'
  say "a1-exit=${PIPESTATUS[0]}"
fi

# GI-3: nothing under the project's path, no guest state of the build, no shell history.
found=""
for path in "$PROJECT_PATH" /var/lib/aviary /root/.bash_history /home/agent/.bash_history; do
  [ -n "$path" ] || continue
  if [ -e "$path" ]; then found="$found $path"; fi
done
if [ -z "$PROJECT_PATH" ]; then
  say "gi3=unknown:no project path"
elif [ -z "$found" ]; then
  say "gi3=ok"
else
  say "gi3=found:${found# }"
fi

say "done"
