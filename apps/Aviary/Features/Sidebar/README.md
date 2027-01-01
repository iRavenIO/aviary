# Sidebar

The sidebar of the main window: the pages, the count of active runs and of runs to review.

## What is here

| File | Content |
|---|---|
| `SidebarView.swift` | Groups, page entries and `SidebarPage`, the list of pages |
| `SidebarLock.swift` | The lock above Settings: open or closed, and the time left |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. It imports no model: `RootView` in [`../Shell`](../Shell/README.md) passes it the
chosen page, the counts (`SidebarCounts`) and the version.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- A view keeps no rule of its own that a Core model can hold and test.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `ShellRenderTests`, `DesignFrameRenderTests`.
They write pictures to `.build/render/`.
