#!/bin/bash
# Builds the netstack, the launcher and the clone tool into ./build and signs
# the launcher ad hoc with the virtualization entitlement. Uses only the Go
# module cache; nothing is fetched.
set -euo pipefail
cd "$(dirname "$0")"

GO=/opt/homebrew/bin/go
export GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPROXY=off GOWORK=off

mkdir -p build
(cd netstack && "$GO" build -o ../build/s2-netstack .)
swiftc -O -o build/s2-launcher launcher/main.swift
swiftc -O -o build/s2-clone tools/clone.swift
codesign --force --sign - --entitlements launcher/entitlements.plist build/s2-launcher
codesign -d --entitlements - build/s2-launcher 2>/dev/null | grep -q com.apple.security.virtualization
echo "built: build/s2-netstack build/s2-launcher build/s2-clone"
