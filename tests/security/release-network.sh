#!/bin/bash
# Release network guard (plan task 21; spec NP-12 and MC-5, question Q1).
# Fails when a build of aviaryd, Release or Debug, references a NAT or bridged network
# attachment, or when a shipped helper holds the development relay (the relay is deleted).
#   release-network.sh              build and check
#   release-network.sh --self-test  prove the scan can fail, without any build
# Spec is silent: the development relay was recognised by the text "devrelay" (a Go build tag or
# package name). No shipped helper may hold it, and gateway/internal/devrelay must not exist.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRATCH="$ROOT/.build/release-check"
FORBIDDEN_NET='VZNATNetworkDeviceAttachment|VZBridgedNetworkDeviceAttachment'
RELAY_MARK='devrelay'
HELPERS='av-netstack av-proxy av-injector'
PROFILES='imagebuilder injector netstack proxy'

# scan_file <pattern> <file> <label>: exit 1 and say why when the file holds the pattern.
scan_file() {
	local pattern="$1" file="$2" label="$3"
	if LC_ALL=C grep -a -q -i -E "$pattern" "$file"; then
		echo "release-network: FAIL: $label ($file) references $pattern" >&2
		return 1
	fi
	return 0
}

self_test() {
	local dir
	dir="$(mktemp -d)"
	trap 'rm -rf "$dir"' RETURN
	head -c 4096 /dev/urandom >"$dir/clean"
	cp "$dir/clean" "$dir/nat"
	printf 'xx_VZNATNetworkDeviceAttachment_xx' >>"$dir/nat"
	cp "$dir/clean" "$dir/bridged"
	printf 'xx_VZBridgedNetworkDeviceAttachment_xx' >>"$dir/bridged"
	cp "$dir/clean" "$dir/relay"
	printf 'gateway/internal/devrelay.Start' >>"$dir/relay"
	scan_file "$FORBIDDEN_NET" "$dir/clean" clean 2>/dev/null || { echo "self-test: clean file was rejected" >&2; return 1; }
	scan_file "$RELAY_MARK" "$dir/clean" clean 2>/dev/null || { echo "self-test: clean file was rejected" >&2; return 1; }
	if scan_file "$FORBIDDEN_NET" "$dir/nat" nat 2>/dev/null; then echo "self-test: injected NAT reference was not found" >&2; return 1; fi
	if scan_file "$FORBIDDEN_NET" "$dir/bridged" bridged 2>/dev/null; then echo "self-test: injected bridged reference was not found" >&2; return 1; fi
	if scan_file "$RELAY_MARK" "$dir/relay" relay 2>/dev/null; then echo "self-test: injected relay was not found" >&2; return 1; fi
	echo "release-network: self-test passed (injected references fail, a clean file passes)"
}

main() {
	cd "$ROOT"
	local status=0 bin

	echo "release-network: building aviaryd in Release"
	swift build -c release --product aviaryd --scratch-path "$SCRATCH"
	bin="$(swift build -c release --product aviaryd --scratch-path "$SCRATCH" --show-bin-path)/aviaryd"
	scan_file "$FORBIDDEN_NET" "$bin" "Release aviaryd" || status=1

	echo "release-network: building aviaryd in Debug"
	swift build --product aviaryd
	bin="$(swift build --product aviaryd --show-bin-path)/aviaryd"
	scan_file "$FORBIDDEN_NET" "$bin" "Debug aviaryd" || status=1

	echo "release-network: building the helpers for Release (no tags)"
	mkdir -p "$SCRATCH/helpers"
	(cd gateway && GOTOOLCHAIN=local CGO_ENABLED=0 /opt/homebrew/bin/go build -trimpath \
		-o "$SCRATCH/helpers/" ./cmd/av-netstack ./cmd/av-proxy ./cmd/av-injector)
	local h p
	for h in $HELPERS; do
		if [ ! -f "$SCRATCH/helpers/$h" ]; then
			echo "release-network: FAIL: helper $h is missing" >&2
			status=1
			continue
		fi
		scan_file "$RELAY_MARK" "$SCRATCH/helpers/$h" "Release $h" || status=1
	done
	for p in $PROFILES; do
		if [ ! -f "sandbox/$p.sb" ]; then
			echo "release-network: FAIL: sandbox/$p.sb is missing" >&2
			status=1
		fi
	done
	if [ -e gateway/internal/devrelay ]; then
		echo "release-network: FAIL: gateway/internal/devrelay exists" >&2
		status=1
	fi

	if [ "$status" -ne 0 ]; then
		exit 1
	fi
	echo "release-network: passed"
}

case "${1:-}" in
--self-test) self_test ;;
"") main ;;
*) echo "usage: $0 [--self-test]" >&2; exit 2 ;;
esac
