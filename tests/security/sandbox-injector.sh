#!/bin/bash
# S-9 for sandbox/injector.sb (plan task 11, rulings G10 and G11): av-injector
# starts under its profile and waits on its descriptors; a probe under the
# same profile may connect out over TCP (to the test's own loopback
# listener), resolve a name through mDNSResponder, read the interface list
# and ask the trust daemon, and is denied file reads outside the base, every
# file write, a listening socket and every exec.
#   sandbox-injector.sh    build, run and check; exit 0 when every check passes
PROFILE_NAME=injector.sb
# shellcheck source-path=SCRIPTDIR source=sandbox-probe/lib.sh
. "$(dirname "$0")/sandbox-probe/lib.sh"

preflight
build_probe
build_go gateway ./cmd/av-injector
SINCE="$(date '+%Y-%m-%d %H:%M:%S')"
P=(-D "HELPER_DIR=$SCRATCH")

check_shared_base
check_no_user_paths

# (1) The real helper, with a stream socket from av-proxy and two pipes for
# control and records. It loads the system roots before it waits.
check_helper_waits stream,pipe,records "$SCRATCH/av-injector" "${P[@]}" -- \
	--proxy-fd 3 --control-fd 4 --record-fd 5 --run-id sandbox-test

# (2) What the helper needs. Resolving localhost goes to mDNSResponder and
# leaves nothing on the network.
start_listener
expect_probe allowed "starting a Go binary" "${P[@]}" -- start
expect_probe allowed "connecting to the test's listener on 127.0.0.1:$PORT" "${P[@]}" -- connect "127.0.0.1:$PORT"
expect_probe allowed "resolving localhost through mDNSResponder" "${P[@]}" -- resolve localhost
expect_probe allowed "reading the interface list (address guard)" "${P[@]}" -- ifaddrs
expect_probe allowed "verifying a certificate with the trust daemon" "${P[@]}" -- verify
expect_probe allowed "passing a socket pair end over a Unix socket" "${P[@]}" -- passfd

# The trust check is real: without HELPER_DIR the Security framework cannot
# build its policy, so the same act fails. This shows the "allowed" above is
# the trust daemon's answer, not a probe that always passes.
expect_probe refused "verifying a certificate when the helper's folder is not readable" \
	-D "HELPER_DIR=$SCRATCH/not-the-helper-folder" -- verify

# (2) What it must not do.
standard_denials "${P[@]}"
expect_probe denied "reading a file inside the helper's folder" "${P[@]}" -- read "$SCRATCH/build-probe.log"
expect_probe denied "reading /Library/Keychains" "${P[@]}" -- read /Library/Keychains
check_violation_logged sandbox-probe "deny(1) network-bind local:*:0" "$SINCE"
check_violation_logged sandbox-probe "deny(1) process-fork" "$SINCE"

finish
