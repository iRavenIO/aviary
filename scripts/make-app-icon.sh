#!/bin/sh
# Makes the app icon set and the menu bar icon from the drawings of the design
# (packaging/artwork). 16 and 32 pt take the drawing with the thicker line.
# Usage: scripts/make-app-icon.sh   (needs only a Mac with the Swift tools)
set -eu
cd "$(dirname "$0")/.."
design=packaging/artwork
assets=apps/Aviary/Resources/Assets.xcassets
icon=$assets/AppIcon.appiconset
bar=$assets/MenuBarIcon.imageset

swift scripts/svg-to-png.swift "$design/aviary-small.svg" \
    "16:$icon/icon_16x16.png" "32:$icon/icon_16x16@2x.png" \
    "32:$icon/icon_32x32.png" "64:$icon/icon_32x32@2x.png"
swift scripts/svg-to-png.swift "$design/aviary.svg" \
    "128:$icon/icon_128x128.png" "256:$icon/icon_128x128@2x.png" \
    "256:$icon/icon_256x256.png" "512:$icon/icon_256x256@2x.png" \
    "512:$icon/icon_512x512.png" "1024:$icon/icon_512x512@2x.png"
swift scripts/svg-to-png.swift "$design/raven-template.svg" \
    "18:$bar/raven-template-18.png" "36:$bar/raven-template-36.png"
