# Images

Builds and keeps the VM disks that runs start from: base images, project images and custom images that a
person prepares by hand. It is the library `AviaryImages`.

## What is here

| Files | Job |
|---|---|
| `AgentDefinition.swift`, `AgentDefinitionContext.swift`, `AgentDefinitionFiles.swift`, `AgentDefinitionSignIn.swift` | What a built-in agent needs, and with `launch.headless` how it takes a task with nobody there |
| `BaseImages.swift`, `BaseImageCheck.swift` | OS download and base image state |
| `BuildQueue.swift`, `BuildDriver.swift`, `BuildNetworkPolicy.swift`, `BuildLog.swift`, `StepFormat.swift` | Run a build in a VM |
| `ImageKey.swift`, `Manifest.swift`, `ImageStatus.swift`, `ImageStore.swift`, `Retention.swift` | Identify, list and remove versions |
| `CustomImageStore.swift`, `ImageSessionDriver.swift` | Images made in a session |
| `RegistryCacheStore.swift` | The Mac cache of container images |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

```swift
let key = try ImageKey.compute(
    ImageKey.Inputs(
        image: image, baseImageDigest: digest, guestBinarySHA256: guest.sha256))
```

From the tests, with the values named for reading.

The key decides when an image must be built again. A build is started with
`aviary image build`. When the base image is missing, that command builds it first.

## Depends on / used by

- Uses `AviaryKit`, `AviaryConfig`, `AviaryStorage`, `AviaryTelemetry`, `AviaryVM`, `AviaryGateway`.
- Used by `AviaryRuns`, the daemon, the `aviary` command and the integration runner.

## Rules here

- One build runs at a time by default (`images.concurrentBuilds`), apart from runs.
- A build does not start when disk space is too low.
- An image whose files are gone counts as missing, whatever the database says. A run start builds a
  missing base by itself.
- The key of a base image covers the pinned downloads (`pins.json` of the image builder). A base also
  records `recipeDigest`, the key's parts without the Ubuntu image: it is compared on a Mac that has
  no verified Ubuntu image on disk. A base without that field is judged by its agent and guest
  versions, so it is not rebuilt only because the field is absent.
- Claude Code enters the base image by its native installer.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryImagesTests\.'
```
