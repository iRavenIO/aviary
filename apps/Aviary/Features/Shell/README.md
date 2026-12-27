# Shell

The frame of the main window: which page it shows, the panels and the service notice.

## What is here

| File | Content |
|---|---|
| `RootView.swift` | The main window and the choice of page |
| `ShellPanels.swift` | The panels that open and close |
| `SidebarLayout.swift` | The widths of the window: what shows at each, from what the person chose |
| `WindowButtons.swift` | Where the window's own buttons stand, so the title row stays clear of them and in line with them |
| `MenuBarIcon.swift` | The two pictures of the menu bar item: at rest, and with an open request |
| `ServiceNotice.swift` | The notice while the daemon does not answer |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`AppModel`.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- The width of the window never writes over what the person chose (`ShellColumns`).
- A view keeps no rule of its own that a Core model can hold and test.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `ShellRenderTests`, `DesignFrameRenderTests`, `PageWidthRenderTests`,
`SessionPageFitTests`.
They write pictures to `.build/render/`.
