#!/bin/bash
# S-9 for sandbox/registry.sb (task K2): av-registry starts under its profile,
# listens on loopback, serves a blob from its cache folder and stops on
# SIGTERM; a probe under the same profile may listen on loopback, read and
# write in the cache folder, resolve a name through mDNSResponder and ask the
# trust daemon, and is denied file reads and writes outside the cache, a
# connection to this Mac's own services and every exec.
#   sandbox-registry.sh    build, run and check; exit 0 when every check passes
# No upstream registry is contacted: the blob is placed in the cache first.
PROFILE_NAME=registry.sb
# shellcheck source-path=SCRIPTDIR source=sandbox-probe/lib.sh
. "$(dirname "$0")/sandbox-probe/lib.sh"

preflight
build_probe
build_go gateway ./cmd/av-registry
SINCE="$(date '+%Y-%m-%d %H:%M:%S')"
CACHE="$SCRATCH/registry-cache"
mkdir -p "$CACHE"
P=(-D "HELPER_DIR=$SCRATCH" -D "CACHE_ROOT=$CACHE")

check_shared_base
check_no_user_paths

# (1) The real helper. A blob and its repository index are put in the cache,
# so a GET is a hit and needs no network.
BLOB="sandbox registry blob"
HEX="$(printf '%s' "$BLOB" | shasum -a 256 | cut -d' ' -f1)"
mkdir -p "$CACHE/blobs/sha256"
printf '%s' "$BLOB" >"$CACHE/blobs/sha256/$HEX"
printf 'library/sandbox\n' >"$CACHE/blobs/sha256/$HEX.repos"
# exec, so the PID is the helper itself (sandbox-exec execs it in turn).
(cd / && exec "$SANDBOX_EXEC" -D "HELPER=$SCRATCH/av-registry" "${P[@]}" -f "$PROFILE" \
	"$SCRATCH/av-registry" -root "$CACHE" -listen 127.0.0.1:0 >"$SCRATCH/registry.out" 2>"$SCRATCH/registry.err") &
HELPER_PID=$!
ADDR=""
for _ in $(seq 100); do
	ADDR="$(sed -n 's/^listening //p' "$SCRATCH/registry.out" 2>/dev/null || true)"
	[ -n "$ADDR" ] && break
	sleep 0.1
done
if [ -z "$ADDR" ]; then
	fail "av-registry did not start under the profile: $(cat "$SCRATCH/registry.err")"
else
	pass "av-registry starts under the profile and listens on $ADDR"
	if [ -d "$CACHE/tmp" ] && [ -d "$CACHE/manifests/sha256" ]; then
		pass "av-registry made its folders in the cache"
	else
		fail "av-registry could not make its folders in the cache"
	fi
	GOT="$(curl -s --max-time 10 "http://$ADDR/v2/sandbox/blobs/sha256:$HEX" || true)"
	if [ "$GOT" = "$BLOB" ]; then
		pass "av-registry serves a cached blob under the profile"
	else
		fail "av-registry did not serve the cached blob: \"$GOT\" $(cat "$SCRATCH/registry.err")"
	fi
	CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X PUT "http://$ADDR/v2/sandbox/blobs/uploads/x" || true)"
	if [ "$CODE" = "405" ]; then
		pass "a push is refused with 405"
	else
		fail "a push answered $CODE"
	fi
fi
kill -TERM "$HELPER_PID" 2>/dev/null || true
HSTATUS=0
wait "$HELPER_PID" || HSTATUS=$?
if [ "$HSTATUS" -eq 0 ]; then
	pass "av-registry ends on SIGTERM with status 0"
else
	fail "av-registry ended with status $HSTATUS: $(cat "$SCRATCH/registry.err")"
fi
if grep -q -i 'operation not permitted' "$SCRATCH/registry.err"; then
	fail "av-registry hit a sandbox denial: $(cat "$SCRATCH/registry.err")"
else
	pass "av-registry logged no sandbox denial"
fi

# (2) What the helper needs.
start_listener
expect_probe allowed "starting a Go binary" "${P[@]}" -- start
expect_probe allowed "opening a listening socket on loopback" "${P[@]}" -- listen
expect_probe allowed "writing a file in the cache folder" "${P[@]}" -- write "$CACHE/written-by-probe"
expect_probe allowed "reading a file in the cache folder" "${P[@]}" -- read "$CACHE/blobs/sha256/$HEX"
expect_probe allowed "resolving localhost through mDNSResponder" "${P[@]}" -- resolve localhost
expect_probe allowed "verifying a certificate with the trust daemon" "${P[@]}" -- verify

# (3) What it must not do.
expect_probe denied "reading the home folder" "${P[@]}" -- read "$HOME"
expect_probe denied "reading /etc/hosts" "${P[@]}" -- read /etc/hosts
expect_probe denied "writing a file next to the cache folder" "${P[@]}" -- write "$SCRATCH/written-by-probe"
expect_probe denied "reading a file next to the cache folder" "${P[@]}" -- read "$SCRATCH/build-probe.log"
expect_probe denied "reading /Library/Keychains" "${P[@]}" -- read /Library/Keychains
expect_probe denied "starting /bin/sh" "${P[@]}" -- exec /bin/sh
expect_probe denied "connecting to a service of this Mac on 127.0.0.1:$PORT" "${P[@]}" -- connect "127.0.0.1:$PORT"
check_violation_logged sandbox-probe "deny(1) process-fork" "$SINCE"

finish
