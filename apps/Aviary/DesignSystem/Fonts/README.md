# Fonts

The font of the app's titles, of its name in the sidebar and of its large numbers. All other text
is the font of the system.

## What is here

| File | Content |
|---|---|
| `SchibstedGrotesk.woff2` | Schibsted Grotesk, Latin letters, one file for the weights 400 to 900 |
| `SchibstedGrotesk-LICENSE.txt` | Its licence, the SIL Open Font License 1.1 |

## How to use it

A view names a text style, never this font. `Font.av(Tokens.textStyle("pageTitle"))` reads the file
through [`DisplayFont.swift`](../DisplayFont.swift). When the file cannot be read, the style is the
bold font of the system.

## Depends on / used by

Schibsted Grotesk, the font of titles, copied with its licence. The whole
folder is a resource of the library `AviaryDesignSystem`
([`Package.swift`](../../../../Package.swift)). [`NOTICE`](../../../../NOTICE) names the font.

## Rules here

- A font and its licence stand side by side, and `NOTICE` names it.
- No font is loaded from another host.

## Tests

```sh
swift test --filter DisplayFontTests
```
