# Setup

The first-launch setup window: one step at a time, the background service, the
command in Terminal, the agents' sign-in and the offer of an account. The account step opens
the server's account page in the browser and can be skipped, unless an administrator requires a
sign-in. It does not open Setup again for a person who finished it before.

## What is here

| File | Content |
|---|---|
| `SetupWindow.swift` | The window: one step, the end, and the buttons between them |
| `DesktopStepCard.swift` | The step that adds Aviary to Claude Desktop |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`SetupModel`, `CommandSetup`, `DesktopStepModel`, `SignInSetupModel`.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- Nothing is written before the person presses the step's button.
- One step is on screen. The window opens at the first one that is not done, so Setup can be left
  and taken up again; a step someone works in stays until Continue.
- Every step fits the window's default size with no scroll (`SetupWindowFitTests`).
- A view keeps no rule of its own that a Core model can hold and test.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `SetupWindowFitTests`,
`DesktopStepRenderTests`.
They write pictures to `.build/render/`.
