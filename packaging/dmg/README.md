# dmg

The picture behind the window of the disk image: the name, the raven, two tiles where the app and the
Applications folder sit, and an arrow between them.

## What is here

| Path | Content |
|---|---|
| `background.svg` | The drawing both pictures come from |
| `background.png` | The picture at 1x, 660 by 400 pixels |
| `background@2x.png` | The picture at 2x, marked as 144 dpi |

## How to use it

`background.svg` is the drawing. After a change, export it at 660 by 400 and at 1320 by 800 pixels as
the two PNG files with any SVG tool, then mark the large one as 144 dpi. `tiffutil` joins the two pictures only with
that mark.

```sh
sips -s dpiWidth 144 -s dpiHeight 144 packaging/dmg/background@2x.png
```

## Depends on / used by

- [`scripts/make-dmg.sh`](../../scripts/make-dmg.sh) puts both pictures into the image and stops
  when one is missing.

## Rules here

- The tiles of the drawing and the icon positions in `scripts/make-dmg.sh` must match (window
  660 by 400 points, icon centres at 260,205 and 510,205).
- The tiles are a middle tone: Finder writes the names in black or white, and both have a contrast
  of 4.58 to 1 on them.

## Tests

None. Open the image that `make dmg-preview` makes and look at the window. That needs a built app
and a signing identity.
