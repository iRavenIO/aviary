#!/bin/sh
# Makes the app icon set: the iRaven raven, beak to the right, on a dark tile in the macOS
# icon shape. The raven is used as it is (apps/Aviary/Resources/Brand/raven-2048.png).
# Usage: scripts/make-app-icon.sh   (needs ImageMagick)
set -eu
cd "$(dirname "$0")/.."
brand=apps/Aviary/Resources/Brand
set_dir=apps/Aviary/Resources/Assets.xcassets/AppIcon.appiconset
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A 1024 canvas, the tile 824 wide with a 185 radius, a soft shadow under it.
magick -size 824x824 gradient:'#1C2130'-'#0A0C12' "$work/ground.png"
magick -size 824x824 xc:none -fill white -draw 'roundrectangle 0,0 823,823 185,185' "$work/mask.png"
magick "$work/ground.png" "$work/mask.png" -alpha off -compose CopyOpacity -composite "$work/tile.png"
magick "$brand/raven-2048.png" -resize 640x640 "$work/raven.png"
magick -size 1024x1024 xc:none \
    \( "$work/tile.png" -background black -shadow 35x14+0+10 \) -gravity center -composite \
    "$work/tile.png" -gravity center -composite \
    "$work/raven.png" -gravity center -composite "$work/master.png"

for spec in 16:icon_16x16 32:icon_16x16@2x 32:icon_32x32 64:icon_32x32@2x 128:icon_128x128 \
    256:icon_128x128@2x 256:icon_256x256 512:icon_256x256@2x 512:icon_512x512 \
    1024:icon_512x512@2x; do
    px=${spec%%:*}
    name=${spec#*:}
    magick "$work/master.png" -resize "${px}x${px}" -strip "$set_dir/$name.png"
done
