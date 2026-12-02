# shellcheck shell=bash
# Shared parts of tests/security/sandbox-*.sh (plan task 11, requirement S-9).
# Sourced, not run. Each test sets PROFILE_NAME before it sources this file.
#
# Every test builds what it needs into a scratch folder under .build/, runs the
# real /usr/bin/sandbox-exec of this Mac, and removes the folder at exit. It
# touches neither ~/.aviary nor ~/Library/Application Support/Aviary. The only
# network use is a loopback listener the test itself opens on 127.0.0.1.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
GO="${GO:-/opt/homebrew/bin/go}"
export GOTOOLCHAIN=local
SANDBOX_EXEC=/usr/bin/sandbox-exec
# SANDBOX_PROFILE replaces the profile under test, to show that a weakened
# profile makes the checks fail. Normal runs leave it unset.
PROFILE="${SANDBOX_PROFILE:-$ROOT/sandbox/$PROFILE_NAME}"

FAILURES=0
CHECKS=0
SERVER_PID=""

mkdir -p "$ROOT/.build"
SCRATCH="$(mktemp -d "$ROOT/.build/sandbox-test.XXXXXX")"
SCRATCH="$(cd "$SCRATCH" && pwd -P)"

cleanup() {
	if [ -n "$SERVER_PID" ]; then
		kill "$SERVER_PID" 2>/dev/null || true
		wait "$SERVER_PID" 2>/dev/null || true
	fi
	rm -rf "$SCRATCH"
}
trap cleanup EXIT

pass() {
	CHECKS=$((CHECKS + 1))
	echo "PASS: $1"
}

fail() {
	CHECKS=$((CHECKS + 1))
	FAILURES=$((FAILURES + 1))
	echo "FAIL: $1"
}

# finish prints the summary and exits 0 only when every check passed.
finish() {
	if [ "$FAILURES" -ne 0 ]; then
		echo "$PROFILE_NAME: $FAILURES of $CHECKS checks failed"
		exit 1
	fi
	echo "$PROFILE_NAME: all $CHECKS checks passed"
}

preflight() {
	if [ "$(uname -s)" != "Darwin" ] || [ ! -x "$SANDBOX_EXEC" ]; then
		echo "FAIL: $SANDBOX_EXEC is missing; these tests run on macOS only"
		exit 1
	fi
	if [ ! -f "$PROFILE" ]; then
		echo "FAIL: $PROFILE is missing"
		exit 1
	fi
	echo "macOS $(sw_vers -productVersion), profile $PROFILE"
}

# build_probe builds the probe as $SCRATCH/sandbox-probe.
build_probe() {
	(cd "$ROOT/tests/security/sandbox-probe" && GOWORK=off "$GO" build -o "$SCRATCH/sandbox-probe" .) \
		>"$SCRATCH/build-probe.log" 2>&1 || {
		cat "$SCRATCH/build-probe.log"
		echo "FAIL: the probe does not build"
		exit 1
	}
	PROBE="$SCRATCH/sandbox-probe"
}

# build_go <module folder> <package> builds one command into $SCRATCH.
build_go() {
	(cd "$ROOT/$1" && "$GO" build -o "$SCRATCH/" "$2") >"$SCRATCH/build-$(basename "$2").log" 2>&1 || {
		cat "$SCRATCH/build-$(basename "$2").log"
		echo "FAIL: $2 does not build"
		exit 1
	}
}

# sandboxed <program> <sandbox-exec -D options...> -- <arguments...>
# Runs the program under the profile, from /, with HELPER set to the program.
# Standard output and error go to $OUT, without the deprecation warning
# sandbox-exec prints; the exit status is in $STATUS.
sandboxed() {
	local program="$1"
	shift
	local params=()
	while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
		params+=("$1")
		shift
	done
	[ "$#" -gt 0 ] && shift
	STATUS=0
	OUT="$(cd / && "$SANDBOX_EXEC" -D "HELPER=$program" "${params[@]+"${params[@]}"}" -f "$PROFILE" \
		"$program" "$@" 2>&1)" || STATUS=$?
	OUT="$(printf '%s\n' "$OUT" | grep -v 'sandbox-exec: .*deprecated' || true)"
}

# unsandboxed <arguments...>: the probe without a sandbox, for the control
# run that shows the act is possible at all, so a denial is the profile's.
unsandboxed() {
	STATUS=0
	OUT="$(cd / && "$PROBE" "$@" 2>&1)" || STATUS=$?
}

# expect_probe <allowed|denied|refused> <label> <sandbox -D options...> -- <act> [argument]
#   allowed  the act succeeds under the profile
#   denied   the act fails with EPERM or EACCES under the profile and
#            succeeds without it
#   refused  the act does not succeed under the profile (any failure)
expect_probe() {
	local want="$1" label="$2"
	shift 2
	local args=()
	while [ "$1" != "--" ]; do
		args+=("$1")
		shift
	done
	shift
	sandboxed "$PROBE" "${args[@]+"${args[@]}"}" -- "$@"
	local got="$STATUS" text="$OUT"
	case "$want" in
	allowed)
		if [ "$got" -eq 0 ]; then pass "$label is allowed"; else fail "$label should be allowed: $text"; fi
		;;
	denied)
		if [ "$got" -ne 10 ]; then
			fail "$label should be denied with EPERM (status $got): $text"
			return
		fi
		if [ "$1" = "write" ] && [ -e "$2" ]; then
			fail "$label: the denied write left a file"
			return
		fi
		unsandboxed "$@"
		[ "$1" = "write" ] && rm -f "$2"
		if [ "$STATUS" -eq 0 ]; then
			pass "$label is denied ($text), and works without the sandbox"
		else
			fail "$label: the control run without the sandbox failed too: $OUT"
		fi
		;;
	refused)
		if [ "$got" -ne 0 ]; then pass "$label is refused ($text)"; else fail "$label should be refused: $text"; fi
		;;
	esac
}

# check_helper_waits <kinds> <helper> <sandbox -D options...> -- <helper arguments...>
# The probe, as aviaryd's stand-in, starts the helper with real inherited
# descriptors, once without and once under the profile. The helper must reach
# its wait on the control channel, still run after the settle time, and end
# on SIGTERM with the same status and the same last log message as without
# the sandbox; never a sandbox kill and never "operation not permitted".
check_helper_waits() {
	local kinds="$1" helper="$2" name
	name="$(basename "$2")"
	shift 2
	local params=()
	while [ "$1" != "--" ]; do
		params+=("$1")
		shift
	done
	shift
	local plain=0 boxed=0 plain_out boxed_out
	plain_out="$(cd / && "$PROBE" launch "$kinds" "$helper" "$@" 2>&1)" || plain=$?
	boxed_out="$(cd / && "$PROBE" launch "$kinds" "$SANDBOX_EXEC" -D "HELPER=$helper" \
		"${params[@]+"${params[@]}"}" -f "$PROFILE" "$helper" "$@" 2>&1)" || boxed=$?
	boxed_out="$(printf '%s\n' "$boxed_out" | grep -v 'sandbox-exec: .*deprecated' || true)"
	printf '%s\n' "$boxed_out" >"$SCRATCH/$name-sandboxed.log"
	if [ "$boxed" -eq 12 ] || [ "$plain" -eq 12 ]; then
		fail "$name did not wait for SIGTERM under the profile: $boxed_out"
	elif printf '%s\n' "$boxed_out" | grep -q -i 'operation not permitted'; then
		fail "$name hit a sandbox denial: $boxed_out"
	elif [ "$boxed" -ne "$plain" ]; then
		fail "$name ended with status $boxed under the profile and $plain without it: $boxed_out"
	elif [ "$(msg_of "$boxed_out")" != "$(msg_of "$plain_out")" ]; then
		fail "$name logged \"$(msg_of "$boxed_out")\" under the profile and \"$(msg_of "$plain_out")\" without it"
	else
		pass "$name starts under the profile, waits on its descriptors and ends on SIGTERM with status $boxed, as without the sandbox"
	fi
}

# msg_of prints the "msg" field of the last JSON line of a helper's log.
msg_of() {
	printf '%s\n' "$1" | grep '^{' | tail -1 | sed -E 's/.*"msg":"([^"]*)".*/\1/'
}

# start_listener opens the test's own loopback listener; its port is $PORT.
start_listener() {
	"$PROBE" serve 60 >"$SCRATCH/listener.out" 2>&1 &
	SERVER_PID=$!
	for _ in $(seq 50); do
		if grep -q '^port ' "$SCRATCH/listener.out" 2>/dev/null; then
			# shellcheck disable=SC2034 # the tests read PORT
			PORT="$(sed -n 's/^port //p' "$SCRATCH/listener.out")"
			return 0
		fi
		sleep 0.1
	done
	echo "FAIL: the loopback listener did not start"
	exit 1
}

# check_shared_base fails when the profile's shared base differs from the one
# in netstack.sb, the reference copy.
check_shared_base() {
	local base='/^;; ---- Shared base/,/^;; ---- End of the shared base/p'
	if diff <(sed -n "$base" "$ROOT/sandbox/netstack.sb") <(sed -n "$base" "$PROFILE") >/dev/null &&
		[ -n "$(sed -n "$base" "$PROFILE")" ]; then
		pass "the shared base is the same as in netstack.sb"
	else
		fail "the shared base differs from netstack.sb"
	fi
}

# check_no_user_paths fails when the profile names a home folder.
check_no_user_paths() {
	# shellcheck disable=SC2016 # $HOME is meant literally
	if grep -v '^[[:space:]]*;' "$PROFILE" | grep -q -E '/Users/|~/|\$HOME'; then
		fail "the profile names a user-specific path"
	else
		pass "the profile names no user-specific path; every variable path is a parameter"
	fi
}

# check_violation_logged <process name> <operation and path>: S-9 asks for a
# logged violation. The kernel writes it to the unified log.
check_violation_logged() {
	local name="$1" what="$2" since="$3"
	for _ in 1 2 3 4 5; do
		/usr/bin/log show --start "$since" --style compact \
			--predicate "eventMessage CONTAINS \"Sandbox: $name(\"" >"$SCRATCH/violations.log" 2>/dev/null || true
		if grep -q -F "$what" "$SCRATCH/violations.log"; then
			pass "the violation \"$what\" is in the system log"
			return
		fi
		sleep 1
	done
	fail "the violation \"$what\" is not in the system log"
}

# standard_denials <sandbox -D options...>: the forbidden acts every profile
# refuses: a read of the home folder and of /etc/hosts, a file write in the
# scratch folder, an exec of /bin/sh and a listening socket.
standard_denials() {
	expect_probe denied "reading the home folder" "$@" -- read "$HOME"
	expect_probe denied "reading /etc/hosts" "$@" -- read /etc/hosts
	expect_probe denied "writing a file in the scratch folder" "$@" -- write "$SCRATCH/written-by-probe"
	expect_probe denied "starting /bin/sh" "$@" -- exec /bin/sh
	expect_probe denied "opening a listening socket" "$@" -- listen
}
