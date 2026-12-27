# tokengen

`aviary-tokengen` writes the colour catalogue of the design system from the token table in
`Tokens.swift`, so colours have one source.

## What is here

| Path | Content |
|---|---|
| `main.swift` | The whole program |

## How to use it

Run from the repository root:

```sh
swift run aviary-tokengen --check   # writes nothing; exit 1 when the catalogue differs
swift run aviary-tokengen           # rewrites apps/Aviary/DesignSystem/Colors.xcassets
```

`--output <folder>` names another catalogue.

## Depends on / used by

- Uses `AviaryDesignSystem` ([design system](../../apps/Aviary/DesignSystem/README.md)).
- Its output is the asset catalogue that the design system bundles.

## Rules here

- Change a colour in `Tokens.swift`, then run the tool. Do not edit the colour sets by hand.

## Tests

```sh
swift run aviary-tokengen --check
```
