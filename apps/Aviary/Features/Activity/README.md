# Activity

The Activity page: what all agents did over a chosen span of time.

## What is here

| File | Content |
|---|---|
| `ActivityPage.swift` | The title row, the filters and the list of steps |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`ActivityModel`.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- The list is lazy: there can be thousands of steps.
- A view keeps no rule of its own that a Core model can hold and test.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `ActivityRenderTests`.
They write pictures to `.build/render/`.
