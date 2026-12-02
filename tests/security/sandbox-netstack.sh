#!/bin/bash
# S-9 for sandbox/netstack.sb (plan task 11, ruling G10): av-netstack starts
# under its profile and waits on its descriptors, and a probe under the same
# profile is denied every file read outside the base, every file write, every
# network use (loopback included) and every exec.
#   sandbox-netstack.sh    build, run and check; exit 0 when every check passes
PROFILE_NAME=netstack.sb
# shellcheck source-path=SCRIPTDIR source=sandbox-probe/lib.sh
. "$(dirname "$0")/sandbox-probe/lib.sh"

preflight
build_probe
build_go gateway ./cmd/av-netstack
SINCE="$(date '+%Y-%m-%d %H:%M:%S')"

check_shared_base
check_no_user_paths

# (1) The real helper, with a datagram socket for the VM, a stream socket to
# av-proxy and a pipe for control and a pipe for records.
check_helper_waits dgram,stream,pipe,records "$SCRATCH/av-netstack" -- \
	--vm-fd 3 --proxy-fd 4 --control-fd 5 --record-fd 6 --mac 02:00:00:00:00:01

# (2) What the helper needs.
expect_probe allowed "starting a Go binary" -- start
expect_probe allowed "passing a socket pair end over a Unix socket (the hand-off)" -- passfd
expect_probe allowed "reading /dev/urandom" -- read /dev/urandom

# (2) What it must not do.
# shellcheck disable=SC2119 # no sandbox parameters for this profile
standard_denials
start_listener
expect_probe denied "connecting to the test's listener on 127.0.0.1:$PORT" -- connect "127.0.0.1:$PORT"
expect_probe refused "resolving localhost" -- resolve localhost
expect_probe refused "verifying a certificate with the trust daemon" -- verify
expect_probe denied "reading the interface list" -- ifaddrs
check_violation_logged sandbox-probe "deny(1) network-outbound remote:*:$PORT" "$SINCE"
check_violation_logged sandbox-probe "deny(1) file-read-data $HOME" "$SINCE"

finish
