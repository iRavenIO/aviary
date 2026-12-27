# Dashboard

The first screen: the numbers of all runs, the newest runs, the base image and the service. Before the
first run it says what to do, with one button.

## What is here

| File | Content |
|---|---|
| `DashboardPage.swift` | The page from the title row down |
| `DashboardRunTable.swift` | The newest runs as a table, its columns and its layout |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`AppModel`, `OpenNetworkNotice`, `BaseBuildText`.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- One main button: New Run. While the base image is missing or its build failed, it is the button that
  opens Images instead.
- The run table never gets wider than its card. Each column is as wide as its longest value, and a
  narrow page leaves out Duration, then Started (`DashboardColumn.dropOrder`). With less
  room still, the page shows the rows of the Runs list.
- A project is named without the code of its folder; two projects of one name keep it (`ProjectNames`).
- The page says nothing about the runs while they are not known: it loads, or says that they are not
  known now.
- Text from a run, a VM or a file is shown as plain text.
- A view keeps no rule of its own that a Core model can hold and test.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `DashboardRenderTests`,
`D3PagesRenderTests`,
`DashboardDesignRenderTests` (every state, windows of 900 to 1600 points, longer words).
They write pictures to `.build/render/`.
