#!/bin/bash
# S-9 for sandbox/diff.sb (M4 plan task 9, rulings H5, H6 and H8):
# av-diff runs under its profile in tree mode and in file mode over a baseline
# and a checkpoint folder, and a probe under the same profile may only read
# those two folders. It is denied a read outside them (a file beside them, a
# link inside the checkpoint that points out, the home folder, /etc/hosts),
# every write (inside the two folders too), every network use and every exec.
# Temporary folders only; no sudo.
#   sandbox-diff.sh    build, run and check; exit 0 when every check passes
PROFILE_NAME=diff.sb
# shellcheck source-path=SCRIPTDIR source=sandbox-probe/lib.sh
. "$(dirname "$0")/sandbox-probe/lib.sh"

preflight
build_probe
build_go helpers/av-diff ./cmd/av-diff
SINCE="$(date '+%Y-%m-%d %H:%M:%S')"

BASE="$SCRATCH/run/baseline"
HEAD="$SCRATCH/run/checkpoints/1"
OUTSIDE="$SCRATCH/outside"
mkdir -p "$BASE/src" "$HEAD/src" "$OUTSIDE"
printf 'one\ntwo\n' >"$BASE/src/a.txt"
printf 'one\n2\n' >"$HEAD/src/a.txt"
printf 'new\n' >"$HEAD/src/b.txt"
printf 'secret outside the run\n' >"$OUTSIDE/secret.txt"
ln -s "$OUTSIDE/secret.txt" "$HEAD/escape"
P=(-D "BASE_DIR=$BASE" -D "HEAD_DIR=$HEAD")
AD="$SCRATCH/av-diff"

check_shared_base
check_no_user_paths

# (1) The real helper, both modes.
tree_run() {
	STATUS=0
	OUT="$(cd / && printf '%s' "$1" | "$SANDBOX_EXEC" -D "HELPER=$AD" "${P[@]}" -f "$PROFILE" \
		"$AD" tree --base "$BASE" --head "$HEAD" 2>&1)" || STATUS=$?
	OUT="$(printf '%s\n' "$OUT" | grep -v 'sandbox-exec: .*deprecated' || true)"
}
file_run() {
	STATUS=0
	OUT="$(cd / && printf '{"v":1,"path":"%s"}' "$1" | "$SANDBOX_EXEC" -D "HELPER=$AD" "${P[@]}" \
		-f "$PROFILE" "$AD" file --base "$BASE" --head "$HEAD" 2>&1)" || STATUS=$?
	OUT="$(printf '%s\n' "$OUT" | grep -v 'sandbox-exec: .*deprecated' || true)"
}
tree_run '{"v":1,"exclude":[],"vmLocal":[],"aviaryFiles":[],"limits":{}}'
if [ "$STATUS" -eq 0 ] && printf '%s\n' "$OUT" | grep -q '"kind":"modified","path":"src/a.txt"' &&
	printf '%s\n' "$OUT" | grep -q '"kind":"added","path":"src/b.txt"' &&
	printf '%s\n' "$OUT" | grep -q '"path":"escape".*"symlink"' &&
	printf '%s\n' "$OUT" | grep -q '"type":"summary"' && ! printf '%s\n' "$OUT" | grep -q -i 'not permitted'; then
	pass "av-diff tree runs under the profile and reports the changes, the link as a link"
else
	fail "av-diff tree under the profile: status $STATUS: $OUT"
fi
file_run src/a.txt
if [ "$STATUS" -eq 0 ] && printf '%s\n' "$OUT" | grep -q '"type":"hunk"' &&
	printf '%s\n' "$OUT" | grep -q '"type":"end"'; then
	pass "av-diff file runs under the profile and returns hunks"
else
	fail "av-diff file under the profile: status $STATUS: $OUT"
fi
file_run escape
if [ "$STATUS" -eq 0 ] && printf '%s\n' "$OUT" | grep -q '"reason":"symlink"' &&
	! printf '%s\n' "$OUT" | grep -q 'secret outside'; then
	pass "av-diff file does not follow a link that points out of the run"
else
	fail "av-diff file on the link: status $STATUS: $OUT"
fi
# The same helper pointed at a folder the profile does not name cannot read it.
STATUS=0
OUT="$(cd / && printf '{"v":1,"exclude":[],"vmLocal":[],"aviaryFiles":[],"limits":{}}' |
	"$SANDBOX_EXEC" -D "HELPER=$AD" "${P[@]}" -f "$PROFILE" \
		"$AD" tree --base "$BASE" --head "$OUTSIDE" 2>&1)" || STATUS=$?
if [ "$STATUS" -ne 0 ] && printf '%s\n' "$OUT" | grep -q 'operation not permitted' &&
	! printf '%s\n' "$OUT" | grep -q 'secret'; then
	pass "av-diff tree cannot read a folder outside the two run folders"
else
	fail "av-diff tree on an outside folder: status $STATUS: $OUT"
fi

# (2) What it needs.
start_listener
expect_probe allowed "starting a Go binary" "${P[@]}" -- start
expect_probe allowed "reading the baseline" "${P[@]}" -- read "$BASE/src/a.txt"
expect_probe allowed "reading the checkpoint" "${P[@]}" -- read "$HEAD/src"

# (2) What it must not do.
standard_denials "${P[@]}"
expect_probe denied "reading a file beside the run folders" "${P[@]}" -- read "$OUTSIDE/secret.txt"
expect_probe denied "reading through a link in the checkpoint that points out" "${P[@]}" -- read "$HEAD/escape"
expect_probe denied "reading the parent of the run folders" "${P[@]}" -- read "$SCRATCH/run"
expect_probe denied "writing a file in the baseline" "${P[@]}" -- write "$BASE/probe-file"
expect_probe denied "writing a file in the checkpoint" "${P[@]}" -- write "$HEAD/probe-file"
expect_probe denied "writing a file beside the run folders" "${P[@]}" -- write "$OUTSIDE/probe-file"
expect_probe denied "connecting to the test's listener on 127.0.0.1:$PORT" "${P[@]}" -- connect "127.0.0.1:$PORT"
expect_probe refused "resolving a name" "${P[@]}" -- resolve localhost
expect_probe denied "starting /bin/bash" "${P[@]}" -- exec /bin/bash
check_violation_logged sandbox-probe "deny(1) file-write-create $BASE/probe-file" "$SINCE"
check_violation_logged sandbox-probe "deny(1) file-read-data $OUTSIDE/secret.txt" "$SINCE"
check_violation_logged sandbox-probe "deny(1) network-outbound" "$SINCE"

finish
