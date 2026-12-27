# Shared

Small views that several pages use and that need the words or paths of the app, so they do not
belong in the design system.

## What is here

| File | Content |
|---|---|
| `ClosedKeysEnvironment.swift` | Carries the closed keys to every view |
| `ContentShape.swift` | Loading in the exact shape of what comes, seen after 400 ms |
| `ListRow.swift` | Rows of a card, the hairline between them, and a sentence with its sign |
| `PathText.swift` | A path in one line, one fact of a card, the width of the column of Settings |

## How to use it

```swift
ContentShape(sentence: "Reading the runs.") { table(sampleRuns) }

Button { open(row) } label: { words(row) }.buttonStyle(ListRowStyle())
```

## Depends on / used by

[`AviaryDesignSystem`](../../DesignSystem/README.md) and the path helper of
[`AviaryAppCore`](../../Core/Sources/README.md). Used by the pages beside this folder: Dashboard,
Review, Settings, Images, Activity, Network, Context and Memory.

## Rules here

- A view that knows no word or path of the app belongs in the design system instead.
- Text from a run, a VM or a file is shown as plain text.

## Tests

```sh
make test-xcode
```

`D3PagesRenderTests` draws them in the pages that use them.
