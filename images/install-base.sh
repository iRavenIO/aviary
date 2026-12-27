#!/bin/bash
# Makes the system of the base image (CONTRACT.md). Runs once, as root, inside the build.
# /prep holds what prepare.py wrote; IMAGE_ID comes from the Dockerfile.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
prep=/prep

# The base image must be the Ubuntu release the VM images use.
want=$(cat "$prep/release")
# shellcheck source=/dev/null
have=$(. /etc/os-release && echo "$VERSION_ID")
if [ "$have" != "$want" ]; then
  echo "install-base: the base image is Ubuntu $have, expected $want" >&2
  exit 1
fi

apt-get update
xargs apt-get install -y --no-install-recommends < "$prep/packages.txt"

# Ubuntu's container image has a user of its own with uid 1000, which belongs to agent.
if id ubuntu >/dev/null 2>&1; then userdel --remove ubuntu; fi
useradd --uid 1000 --user-group --create-home --shell /bin/bash agent
passwd --lock agent >/dev/null

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
# shellcheck source=/dev/null
. "$prep/download.sh"
# shellcheck source=/dev/null
. "$prep/node.env"
download "$NODE_URL" "$stage/node.tar"
echo "$NODE_SHA256  $stage/node.tar" | sha256sum --check --status
install -d -o root -g root -m 0755 /opt/nodejs
tar -xf "$stage/node.tar" -C /opt/nodejs --strip-components=1 --no-same-owner
for bin in /opt/nodejs/bin/*; do
  ln -sf "$bin" /usr/local/bin/
done
[ "$(node --version)" = "v$NODE_VERSION" ]

install -o root -g root -m 0755 "$prep/sudo-front" /usr/local/bin/sudo
# The guest program is a later layer; these links name it.
ln -sfn /usr/local/libexec/aviary-guest /usr/local/bin/aviary-request
ln -sfn /usr/local/libexec/aviary-guest /usr/local/bin/aviary-sift
install -d -o root -g root -m 0755 /etc/aviary /usr/share/aviary
install -o root -g root -m 0644 "$prep/ssh_config" /etc/ssh/ssh_config.d/50-aviary.conf
printf '{"imageId": "%s"}\n' "$IMAGE_ID" > /etc/aviary/image.json
# Packages are not pinned one by one. This list says what a build got.
# shellcheck disable=SC2016
dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' > /usr/share/aviary/packages.txt

# The real sudo is the only program that keeps a setuid bit.
real=$(readlink -f /usr/bin/sudo)
find / -xdev -type f -perm /6000 ! -path "$real" -exec chmod a-s {} +

# Package manager state, logs and everything that differs from build to build.
apt-get clean
rm -rf /var/lib/apt/lists/* /var/cache/apt/*.bin /var/cache/ldconfig/aux-cache /etc/ssh/ssh_host_*
find /var/log -type f -delete
: > /etc/machine-id
