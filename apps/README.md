# apps

The graphical programs of Aviary. There is one today: the Mac app.
The daemon (`daemon/aviaryd`) does the work; an app shows it and asks for it over XPC (the message
system between programs of macOS).

## What is here

| Directory | Content |
|---|---|
| [`Aviary/`](Aviary/README.md) | The Aviary app for macOS |

## How to use it

Build the app from the repository root:

```sh
make app
```

The result is `.build/xcode/Build/Products/Debug/Aviary.app`.

## Depends on / used by

The app uses the shared Swift package [`AviaryKit`](../shared/AviaryKit/README.md).
[`project.yml`](../project.yml) describes the Xcode targets. [`Package.swift`](../Package.swift)
describes the library targets of the app (`AviaryAppCore`, `AviaryDesignSystem`).

## Tests

```sh
swift test --filter 'AviaryAppCoreTests|AviaryDesignSystemTests'
make test-xcode
```
