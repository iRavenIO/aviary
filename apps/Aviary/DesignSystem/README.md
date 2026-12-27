# DesignSystem

The library `AviaryDesignSystem`: the colours, type styles, icons and shared views of the app.
It knows nothing of the daemon. A view takes plain values.

## What is here

| Path | Content |
|---|---|
| `Tokens.swift` | The design tokens as data, with no UI framework |
| `Color+Aviary.swift` | Reads the colours by name, as `Color.av`, and the text styles, as `Font.av` |
| `DisplayFont.swift` | Makes the bold of Schibsted Grotesk from the module's own file |
| [`Fonts/`](Fonts/README.md) | The font of titles and large numbers, with its licence |
| [`Components/`](Components/README.md) | Shared views |
| `Colors.xcassets/` | Generated colour sets and the map data |
| `Tests/AviaryDesignSystemTests/` | Tests of tokens, contrast and component text |

## How to use it

Change a colour in `Tokens.swift`, then write the colour sets again:

```sh
swift run aviary-tokengen
swift run aviary-tokengen --check
```

`--check` writes nothing and exits 1 when the folder differs from the table.

## Depends on / used by

Depends on no other module of the repository. Used by the app target, the render tests and
`tools/tokengen` (see [`Package.swift`](../../../Package.swift)).

## Rules here

- The values are those of `Tokens.swift`. A test holds
  the same table again, written out by hand.
- Colour has a meaning: six kinds for the entries of a log (`kindSeaGround`, `kindSeaWord`), four colours
  for the parts of a chart (`data1` to `data4`), and a colour per state of a run. An agent has none.
- View code writes no raw colour, font size, corner radius, gradient or shadow. It names a token.
  `scripts/check-design-values.py` finds what does not.
- The accent is a ground, never text and never a thin line. Text on it is `onAccent`; a thin shape is
  `mark`, and a word that takes a click is `link`.
- The look is flat: a card has a line in `separator`.
- Components take their own small models, so the library does not depend on the daemon's types.

## Tests

```sh
swift test --filter AviaryDesignSystemTests
```
