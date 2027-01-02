#!/bin/bash
# sandbox/remote.sb: av-remote starts under its profile and waits on its socket;
# a probe under the same profile may connect to one named port of this Mac (the
# test's own listener) and to no other of it, resolve a name, ask the trust daemon and use its own
# folder, and is denied every other file, a listening socket and every exec.
#   sandbox-remote.sh    build, run and check; exit 0 when every check passes
PROFILE_NAME=remote.sb
# shellcheck source-path=SCRIPTDIR source=sandbox-probe/lib.sh
. "$(dirname "$0")/sandbox-probe/lib.sh"

export GOWORK=off
preflight
build_probe
build_go go/client ./cmd/av-remote
FOLDER="$SCRATCH/own"
mkdir "$FOLDER"
echo "what is sent" >"$FOLDER/in"
P=(-D "HELPER_DIR=$SCRATCH" -D "FOLDER=$FOLDER")

check_shared_base
check_no_user_paths

check_helper_waits stream "$SCRATCH/av-remote" "${P[@]}" -- --socket-fd 3 --folder "$FOLDER"

start_listener
expect_probe allowed "starting a Go binary" "${P[@]}" -- start
expect_probe allowed "connecting to the one port of a relay on this Mac" "${P[@]}" -D "RELAY=localhost:$PORT" -- connect "127.0.0.1:$PORT"
expect_probe denied "connecting to this Mac when no relay is named" "${P[@]}" -- connect "127.0.0.1:$PORT"
expect_probe denied "connecting to another port than the relay's" "${P[@]}" -D "RELAY=localhost:1" -- connect "127.0.0.1:$PORT"
expect_probe allowed "resolving localhost through mDNSResponder" "${P[@]}" -- resolve localhost
expect_probe allowed "verifying a certificate with the trust daemon" "${P[@]}" -- verify
expect_probe allowed "reading a file of its own folder" "${P[@]}" -- read "$FOLDER/in"
expect_probe allowed "writing a file in its own folder" "${P[@]}" -- write "$FOLDER/out"

standard_denials "${P[@]}"
expect_probe denied "reading a file beside its folder" "${P[@]}" -- read "$SCRATCH/build-probe.log"
expect_probe denied "reading /Library/Keychains" "${P[@]}" -- read /Library/Keychains

# The folder that a run has a live copy of, for the helper that holds the line of that run.
PROJECT="$SCRATCH/project"
mkdir "$PROJECT"
echo "of the person" >"$PROJECT/in"
ln -s /etc/hosts "$PROJECT/out-of-it"
expect_probe denied "reading the folder of a run that this helper does not hold" "${P[@]}" -- read "$PROJECT/in"
L=("${P[@]}" -D "PROJECT=$PROJECT" -D "STATE=$SCRATCH/state")
mkdir "$SCRATCH/state"
expect_probe allowed "reading the folder of the run" "${L[@]}" -- read "$PROJECT/in"
expect_probe allowed "writing the folder of the run" "${L[@]}" -- write "$PROJECT/new"
expect_probe allowed "writing what the copy keeps" "${L[@]}" -- write "$SCRATCH/state/new"
expect_probe denied "reading through a link out of the folder" "${L[@]}" -- read "$PROJECT/out-of-it"
expect_probe denied "reading beside the folder of the run" "${L[@]}" -- read "$SCRATCH/build-probe.log"

# A link that the helper leaves behind would lead a later reader out of the folder.
link() { "$SANDBOX_EXEC" -D HELPER=/bin/ln "${P[@]}" -f "$PROFILE" /bin/ln "$@" 2>/dev/null; }
if link -s /etc/hosts "$FOLDER/link" || [ -L "$FOLDER/link" ]; then
	fail "a symbolic link was made in the folder"
elif ln -s /etc/hosts "$FOLDER/link"; then
	pass "making a symbolic link in its folder is denied, and works without the sandbox"
else
	fail "ln does not work here, so nothing is shown"
fi
finish
