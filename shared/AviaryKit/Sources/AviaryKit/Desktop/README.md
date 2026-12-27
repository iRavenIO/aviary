# Desktop

Makes a run reachable from Claude Desktop over SSH without the person editing files.

## What is here

| File | Content |
|---|---|
| `DesktopSSHSetup.swift` | Makes `Host aviary` known to Claude Desktop |
| `SSHHostBlock.swift` | The `Host` block of a run |

## How to use it

```swift
let setup = DesktopSSHSetup(home: trialHomePath)   // a temporary folder, not your home
```

## Depends on / used by

Used by `aviary desktop`, `aviary ssh-config` and the app's Settings and setup.

## Rules here

- Desktop setup happens only when the person turns it on.
- Tests use temporary folders, never the real SSH configuration.

## Tests

```sh
swift test --filter AviaryKitTests
```
