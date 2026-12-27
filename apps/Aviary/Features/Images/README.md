# Images

The Images page: the base and golden VM images, and the container image cache.

## What is here

| File | Content |
|---|---|
| `ImagesPage.swift` | The page with its two tabs |
| `VMImagesTab.swift` | The base image, the project images and the golden images |
| `BaseImagePicker.swift` | One row per base image the daemon can build |
| `GoldenImageRow.swift` | One golden image version |
| `ImageSessionSheet.swift` | A root shell in the VM that edits a golden image |
| `BuildLogView.swift` | The last lines of a base image build |
| `ContainerImagesTab.swift` | The container image cache |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`GoldenImagesModel`, `ImageSessionModel`, `ContainerImagesModel`, `BaseImageChoice`.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- A question before a deletion names the image and how much space it frees.
- A view keeps no rule of its own that a Core model can hold and test.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `ImagesRenderTests`, `GoldenImagesRenderTests`,
`ContainerImagesRenderTests`.
They write pictures to `.build/render/`.
