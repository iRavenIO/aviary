#!/bin/bash
# S-9 for sandbox/proxy.sb (plan task 11, rulings G10 and G12): av-proxy starts
# under its profile with the rules folder, loads the schemas and waits on its
# descriptors, and a probe under the same profile may read the rules folder
# and nothing else outside the base, and is denied every file write, every
# network use (loopback included) and every exec.
#   sandbox-proxy.sh    build, run and check; exit 0 when every check passes
PROFILE_NAME=proxy.sb
# shellcheck source-path=SCRIPTDIR source=sandbox-probe/lib.sh
. "$(dirname "$0")/sandbox-probe/lib.sh"

preflight
build_probe
build_go gateway ./cmd/av-proxy
SINCE="$(date '+%Y-%m-%d %H:%M:%S')"

# A copy of the shipped rules folder, so a write that got through would not
# touch the tree.
RULES="$SCRATCH/rules"
cp -R "$ROOT/apps/Aviary/Resources/rules" "$RULES"
P=(-D "RULES_DIR=$RULES")

check_shared_base
check_no_user_paths

# (1) The real helper, with stream sockets from av-netstack and to
# av-injector, a pipe for control and a pipe for its records (the CA
# certificate is its first record). It loads every schema in the rules folder
# before it waits.
check_helper_waits stream,stream,pipe,records "$SCRATCH/av-proxy" "${P[@]}" -- \
	--netstack-fd 3 --injector-fd 4 --control-fd 5 --record-fd 6 --rules "$RULES" --run-id sandbox-test

# The same helper given a rules folder outside RULES_DIR cannot load it.
OTHER="$SCRATCH/other-rules"
cp -R "$RULES" "$OTHER"
sandboxed "$SCRATCH/av-proxy" "${P[@]}" -- --netstack-fd 3 --injector-fd 4 --control-fd 5 --record-fd 6 \
	--rules "$OTHER" --run-id sandbox-test
if [ "$STATUS" -eq 1 ] && printf '%s\n' "$OUT" | grep -q 'rules folder: .*operation not permitted'; then
	pass "av-proxy cannot load a rules folder outside RULES_DIR"
else
	fail "av-proxy should fail to load a rules folder outside RULES_DIR (status $STATUS): $OUT"
fi

# (2) What the helper needs.
SCHEMA="$(find "$RULES" -name '*.json' | head -1)"
expect_probe allowed "starting a Go binary" "${P[@]}" -- start
expect_probe allowed "listing the rules folder" "${P[@]}" -- read "$RULES"
expect_probe allowed "reading a schema in the rules folder" "${P[@]}" -- read "$SCHEMA"
expect_probe allowed "passing a socket pair end over a Unix socket (the hand-off)" "${P[@]}" -- passfd

# (2) What it must not do.
standard_denials "${P[@]}"
expect_probe denied "writing a file in the rules folder" "${P[@]}" -- write "$RULES/added.request.json"
expect_probe denied "reading a rules folder outside RULES_DIR" "${P[@]}" -- read "$OTHER"
start_listener
expect_probe denied "connecting to the test's listener on 127.0.0.1:$PORT" "${P[@]}" -- connect "127.0.0.1:$PORT"
expect_probe refused "resolving localhost" "${P[@]}" -- resolve localhost
expect_probe refused "verifying a certificate with the trust daemon" "${P[@]}" -- verify
check_violation_logged sandbox-probe "deny(1) network-outbound remote:*:$PORT" "$SINCE"
check_violation_logged sandbox-probe "deny(1) file-write-create $RULES/added.request.json" "$SINCE"

finish
