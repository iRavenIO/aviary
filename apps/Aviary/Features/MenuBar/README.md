# MenuBar

The panels under the menu bar icon.

## What is here

| File | Content |
|---|---|
| `MenuBarPopover.swift` | The menu bar panel with its cards |
| `AccessRequestPanel.swift` | The panel for an open access request |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`PanelSummary`, `AccessRequestPanelText`.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- One main button: New Run. A state is a sign and a word, and a value the service has not told yet is
  "Not known yet", never "None".
- Text from a run, a VM or a file is shown as plain text.
- A view keeps no rule of its own that a Core model can hold and test.
- An access request's reason is the agent's own text; the panel does not trust it. It stands as a
  quote under "The agent says:", and long text scrolls in its own place.
- The panel fills the same answer as the dialog: "Once" or none. No key answers it.
- Root and the SSH key have the warning and the help of the dialog, from one source.
- An SSH key request shows the key, the server, the user (when it is not `git`) and the
  fingerprint as plain text, with invisible characters shown, and says that the key stays on
  this Mac. The server's name is never cut, so its real domain can be read.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `MenuBarRenderTests`, `DashboardDesignRenderTests`,
`AccessRequestPanelRenderTests`.
They write pictures to `.build/render/`.
