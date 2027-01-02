#!/bin/bash
# Installs the program of each agent definition (prepare.py --layer agents). Runs once, as root,
# inside the build. /prep/agents.tsv holds one download a row:
# command, form (binary or tar), address, SHA-256, member of the tar, destination.
# A tar must hold exactly one regular file with the stated name.
set -euo pipefail
prep=/prep
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
# shellcheck source=/dev/null
. "$prep/download.sh"

while IFS=$'\t' read -r command form url want member dest; do
  # One time limit for each program, not one for all of them (download.sh counts SECONDS).
  SECONDS=0
  file=$stage/$command
  download "$url" "$file" </dev/null
  echo "$want  $file" | sha256sum --check --status
  if [ "$form" = tar ]; then
    [ "$(tar -tzf "$file")" = "$member" ]
    [[ "$(tar -tvzf "$file")" == -* ]]
    mkdir "$stage/out"
    tar -xzf "$file" -C "$stage/out" --no-same-owner "$member"
    [ -f "$stage/out/$member" ] && [ ! -L "$stage/out/$member" ]
    mv "$stage/out/$member" "$file.member"
    rmdir "$stage/out"
    file=$file.member
  fi
  install -o root -g root -m 0755 "$file" "$dest"
done < "$prep/agents.tsv"

# The licences of the programs, in an image for everybody.
if [ -d "$prep/licenses" ]; then
  install -d -o root -g root -m 0755 /usr/share/licenses
  cp -R --no-preserve=mode,ownership "$prep/licenses/." /usr/share/licenses/
fi

# Each definition's own check, as agent, with a home that is thrown away.
home=$(mktemp -d)
chown agent:agent "$home"
sh "$prep/verify.sh" "$home"
rm -rf "$home"

printf '{"imageId": "%s"}\n' "$IMAGE_ID" > /etc/aviary/image.json
