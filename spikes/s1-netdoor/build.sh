#!/bin/bash
# Builds the netstack and the launcher into ./build and signs the launcher.
set -euo pipefail
cd "$(dirname "$0")"

GO=/opt/homebrew/bin/go
export GOTOOLCHAIN=local

mkdir -p build
(cd netstack && "$GO" build -o ../build/s1-netstack .)
swiftc -O -o build/s1-launcher launcher/main.swift
codesign --force --sign - --entitlements launcher/entitlements.plist build/s1-launcher
codesign -d --entitlements - build/s1-launcher 2>/dev/null | grep -q virtualization
echo "built: build/s1-netstack build/s1-launcher"
