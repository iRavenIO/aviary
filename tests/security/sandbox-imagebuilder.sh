#!/bin/bash
# S-9 for sandbox/imagebuilder.sb (plan task 11, rulings G10 and G11):
# avx-imagebuilder runs under its profile (version, usage, seed into the work
# folder, convert from the output folder), and a probe under the same profile
# may read and write only the work and output folders, read the inputs, and
# connect out on port 443 only; it is denied other reads and writes, other
# ports (loopback to the test's listener included), a listening socket and
# every exec.
#   sandbox-imagebuilder.sh    build, run and check; exit 0 when every check passes
PROFILE_NAME=imagebuilder.sb
# shellcheck source-path=SCRIPTDIR source=sandbox-probe/lib.sh
. "$(dirname "$0")/sandbox-probe/lib.sh"

preflight
build_probe
build_go imagebuilder ./cmd/avx-imagebuilder
SINCE="$(date '+%Y-%m-%d %H:%M:%S')"

WORK="$SCRATCH/work"
OUTPUT="$SCRATCH/output"
INPUTS="$SCRATCH/inputs"
mkdir -p "$WORK" "$OUTPUT" "$INPUTS/guest"
# The inputs as the app bundle lays them out in Contents/Resources.
cp -R "$ROOT/imagebuilder/templates" "$INPUTS/cloud-init"
cp "$ROOT/guest/linux/packaging/aviary-guest.service" "$INPUTS/guest/"
printf 'not a real guest binary\n' >"$INPUTS/guest/aviary-guest-linux-arm64"
AGENT_VERSION="$(sed -n 's/^[[:space:]]*ClaudeCodeVersion[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' \
	"$ROOT/imagebuilder/internal/seed/pins.go")"
P=(-D "HELPER_DIR=$SCRATCH" -D "WORK_DIR=$WORK" -D "OUTPUT_DIR=$OUTPUT" -D "INPUTS_DIR=$INPUTS")
IB="$SCRATCH/avx-imagebuilder"

check_shared_base
check_no_user_paths

# (1) The real helper.
sandboxed "$IB" "${P[@]}" -- version
if [ "$STATUS" -eq 0 ] && [ "$OUT" = "avx-imagebuilder 0.0.0" ]; then
	pass "avx-imagebuilder version runs under the profile"
else
	fail "avx-imagebuilder version under the profile: status $STATUS: $OUT"
fi
sandboxed "$IB" "${P[@]}" --
if [ "$STATUS" -eq 2 ] && printf '%s\n' "$OUT" | grep -q '^usage: avx-imagebuilder'; then
	pass "avx-imagebuilder with no command prints its usage and exits 2 under the profile"
else
	fail "avx-imagebuilder usage under the profile: status $STATUS: $OUT"
fi

seed() {
	sandboxed "$IB" "${P[@]}" -- seed -templates "$INPUTS/cloud-init" -guest "$INPUTS/guest/aviary-guest-linux-arm64" \
		-unit "$INPUTS/guest/aviary-guest.service" -image-id sandbox-test -instance-id sandbox-test \
		-agent-version "$AGENT_VERSION" -out "$1"
}
# The ISO library stages its files in a new folder under TMPDIR, so aviaryd
# must set TMPDIR to a folder inside WORK_DIR (plan task 20).
export TMPDIR="$WORK"
seed "$WORK/seed.iso"
if [ "$STATUS" -eq 0 ] && [ -s "$WORK/seed.iso" ]; then
	pass "avx-imagebuilder seed reads the inputs and writes the ISO in the work folder"
else
	fail "avx-imagebuilder seed under the profile: status $STATUS: $OUT"
fi
seed "$SCRATCH/seed-outside.iso"
if [ "$STATUS" -eq 1 ] && [ ! -e "$SCRATCH/seed-outside.iso" ] &&
	printf '%s\n' "$OUT" | grep -q 'operation not permitted'; then
	pass "avx-imagebuilder seed cannot write an ISO outside the work and output folders"
else
	fail "avx-imagebuilder seed outside the folders: status $STATUS: $OUT"
fi
export TMPDIR="$SCRATCH"
seed "$WORK/seed-tmp.iso"
if [ "$STATUS" -eq 1 ] && printf '%s\n' "$OUT" | grep -q "mkdir $SCRATCH/.*operation not permitted"; then
	pass "avx-imagebuilder seed fails when TMPDIR is outside the work folder"
else
	fail "avx-imagebuilder seed with TMPDIR outside: status $STATUS: $OUT"
fi
export TMPDIR="$WORK"

# convert reads the downloaded image in the output folder. Not a real qcow2
# here: the read must get through and the parser must refuse the content.
printf 'not a qcow2 image\n' >"$OUTPUT/image.img"
sandboxed "$IB" "${P[@]}" -- convert -in "$OUTPUT/image.img" -out "$WORK/disk.raw" -size 1048576
if [ "$STATUS" -eq 1 ] && ! printf '%s\n' "$OUT" | grep -q 'operation not permitted'; then
	pass "avx-imagebuilder convert reads the image in the output folder (and refuses its content)"
else
	fail "avx-imagebuilder convert from the output folder: status $STATUS: $OUT"
fi
cp "$OUTPUT/image.img" "$SCRATCH/image.img"
sandboxed "$IB" "${P[@]}" -- convert -in "$SCRATCH/image.img" -out "$WORK/disk.raw" -size 1048576
if [ "$STATUS" -eq 1 ] && printf '%s\n' "$OUT" | grep -q 'operation not permitted'; then
	pass "avx-imagebuilder convert cannot read an image outside the folders"
else
	fail "avx-imagebuilder convert from outside: status $STATUS: $OUT"
fi

# (2) What the builder needs.
start_listener
expect_probe allowed "starting a Go binary" "${P[@]}" -- start
expect_probe allowed "writing a file in the work folder" "${P[@]}" -- write "$WORK/probe-file"
expect_probe allowed "writing a file in the output folder" "${P[@]}" -- write "$OUTPUT/probe-file"
expect_probe allowed "reading the inputs folder" "${P[@]}" -- read "$INPUTS/cloud-init"
expect_probe allowed "resolving localhost through mDNSResponder" "${P[@]}" -- resolve localhost
expect_probe allowed "reading the interface list (address guard)" "${P[@]}" -- ifaddrs
expect_probe allowed "verifying a certificate with the trust daemon" "${P[@]}" -- verify

# (2) What it must not do.
standard_denials "${P[@]}"
expect_probe denied "writing a file in the inputs folder" "${P[@]}" -- write "$INPUTS/probe-file"
expect_probe denied "connecting to the test's listener on 127.0.0.1:$PORT (not port 443)" "${P[@]}" -- connect "127.0.0.1:$PORT"
check_violation_logged sandbox-probe "deny(1) file-write-create $INPUTS/probe-file" "$SINCE"
check_violation_logged sandbox-probe "deny(1) network-outbound remote:*:$PORT" "$SINCE"

finish
