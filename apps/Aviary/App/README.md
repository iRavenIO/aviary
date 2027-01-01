# App

The entry point of the Mac app. It makes the one app model, opens the main window and the menu bar
item, and handles what macOS sends to the app.

## What is here

| File | Content |
|---|---|
| `AviaryApp.swift` | `@main`: the window and menu bar scenes; starts and stops the model |
| `LockWatcher.swift` | Closes the lock when the screen locks or the Mac sleeps |
| `MainWindowFrame.swift` | Gives the main window its saved size and place and keeps them |
| `AccountAdapter.swift` | Joins the account package (`shared/AviaryAccount`) to the account model, and hands the policy to the daemon |
| `StatusItemController.swift` | The menu bar item; keeps the Dock icon in step with open windows and the Dock setting |
| `AccessRequestPresenter.swift` | Receives clicks and answers on access request notifications |

## How to use it

Build and open the app from the repository root; see [the app's README](../README.md).

```sh
make app
```

## Depends on / used by

Uses [`AviaryAppCore`](../Core/Sources/README.md) for the model and the screens in `Features/`.
Only the `Aviary` app target in [`project.yml`](../../../project.yml) compiles this folder. The
render tests do not compile it.

## Rules here

- The app has one model. The scenes share it.
- A notification's text crosses to the main actor as plain strings.

## Tests

This folder has no tests of its own. The logic it calls is tested in
[`Core/Tests`](../Core/Tests/README.md):

```sh
swift test --filter AviaryAppCoreTests
```
