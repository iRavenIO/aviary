# Tests

The tests of the app's screens, in the Xcode target `AviaryAppTests`. They render views with
`ImageRenderer`; the app is not launched.

## What is here

| Folder | Content |
|---|---|
| `AviaryAppTests/` | Render and layout tests per screen, and their model fixtures. `MemoryDefaults.swift` keeps preferences in memory; use it in place of a `UserDefaults` suite |

`AccessibilityWalkTests.swift` reads every main page and the tabs of a run as VoiceOver does. A label belongs on an
element: put `.accessibilityElement(children: .contain)` before `.accessibilityLabel` on a container. Without it a
selectable text inside ends the app.

## How to use it

```sh
make test-xcode
```

It builds the Go helpers, makes the Xcode project and runs this target and the design system tests.
Render tests write PNG files under `.build/render/`; look at them.

## Depends on / used by

The target compiles [`Features/`](../Features/README.md) with these files
([`project.yml`](../../../project.yml)). Model tests without views are in
[`Core/Tests`](../Core/Tests/README.md).
