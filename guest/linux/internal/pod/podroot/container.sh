#!/bin/bash
# Runs the tests of the real machine in containers. For root on a Linux with Podman.
#
#   container.sh <pod.test> [image]
#
# Without an image it makes one of this system's own programs, so that nothing is downloaded. It needs ip, nft,
# git, update-ca-certificates, perl and bash. pod.test is what `go test -c -tags podroot` gives.
set -uo pipefail
[ $# -ge 1 ] && [ -f "$1" ] || { echo "usage: container.sh <pod.test> [image]" >&2; exit 2; }
program=$(realpath "$1")
image=${2:-}
tests='InAPod|Belong|LeftBehind|Reaps'
# Those that must be there. A test that did not run is a failure here.
all='TestTheFirstProcessReaps TestTheProgramInAPod TestTheTerminalBelongsToTheProgram
TestSignalAllEndsWhatIsLeftBehind TestFilesBelongToTheProgram TestACloneIntoAFolderOfRootInAPod TestAHintThatBelongsToTheProgram'
# The runtimes of the clusters let a container open /dev/net/tun. Podman's does not
# unless it is told to.
four=(--cap-drop=all --cap-add=NET_ADMIN --cap-add=MKNOD --cap-add=SETUID --cap-add=SETGID
  --device-cgroup-rule='c 10:200 rwm')

if [ -z "$image" ]; then
  image=localhost/podroot
  tar -C / --one-file-system --exclude=usr/lib/modules --exclude=usr/lib/firmware --exclude=usr/share/doc \
    --exclude=usr/share/man --exclude=usr/share/locale --exclude=usr/src --exclude=usr/lib/node_modules \
    --exclude=usr/local/lib -c bin sbin lib usr etc | podman import - "$image" >/dev/null || exit 1
fi

status=0
# one <name> <arguments of podman ...>
one() {
  local name=$1 out left=""
  shift
  echo "=== container: $name"
  out=$(podman run --rm --pull=never --tmpfs /tmp:mode=1777,exec "$@" -v "$program:/pod.test:ro" "$image" \
    /pod.test -test.v -test.timeout 10m -test.run "$tests" 2>&1)
  local code=$?
  echo "$out"
  for t in $all; do grep -q "^--- PASS: $t " <<<"$out" || left="$left $t"; done
  if [ "$code" -ne 0 ] || [ -n "$left" ]; then
    echo "=== $name: status $code, not passed:${left:- none}"
    status=1
  else
    echo "=== $name: all passed"
  fi
}

one "the four capabilities, the default profile" "${four[@]}"
# A cluster can have no profile for its containers. The program's own filter must then be enough.
one "the four capabilities, no profile" "${four[@]}" --security-opt seccomp=unconfined
# Without the rights of the pod: the guest must be refused its device, and starts nothing then.
one "an ordinary container" --env PODROOT_ORDINARY=1
exit $status
