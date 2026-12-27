# Memory

The Memory page: the memory each agent keeps for each project.

## What is here

| File | Content |
|---|---|
| `MemoryPage.swift` | Title row, the changes to notebooks, the links, and each project with its memory files |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`MemoryPageModel`.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- Only the first change that waits has the filled button.
- An action ends with a sentence: what was saved, or what failed and what is kept.
- A view keeps no rule of its own that a Core model can hold and test.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `MemoryRenderTests`, `MemoryFilesRenderTests`.
They write pictures to `.build/render/`.
