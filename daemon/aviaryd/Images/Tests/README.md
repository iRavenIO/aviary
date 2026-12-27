# Tests

Tests of definitions, builds, keys and retention. Builds run with a fake VM. They test
[`Images`](../README.md).

## What is here

| Files | What they cover |
|---|---|
| `AviaryImagesTests/Agent*` | Agent definitions |
| `AviaryImagesTests/Build*`, `BaseBuild*`, `StepFormatTests.swift`, `StepOutputTests.swift` | The build path, with `BuildDriverFakes.swift` |
| `AviaryImagesTests/Image*`, `ManifestTests.swift`, `RetentionTests.swift` | Keys, status, stores |
| `AviaryImagesTests/CustomImage*`, `RegistryCacheStoreTests.swift` | Custom images and the container cache |

## Depends on / used by

- The test target `AviaryImagesTests` in [`Package.swift`](../../../../Package.swift).

## Rules here

- Tests use temporary folders. They never use the real `~/.aviary` or data folder.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryImagesTests\.'
```
