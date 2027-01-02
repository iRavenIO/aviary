# docs/images

The pictures in the [README of the repository](../../README.md): the main window of Aviary in dark and in light.

| File | Shows |
|---|---|
| `run-dark.png`, `run-light.png` | A live run: the list of runs, the terminal of the agent, the panel with context and tokens |
| `review-dark.png`, `review-light.png` | The changes of a run, file by file, before they reach your folder |
| `network-dark.png`, `network-light.png` | The requests of a run, two of them blocked, beside its list of allowed hosts |

They are the app's own views, drawn in a real window at two pixels for each point, and not a screenshot of somebody's work.
The project `pet-shop`, its runs and its numbers are made up, and no name, path or account of a person is in them.

## How to make them again

After a change of these views:

```sh
make build-go && xcodegen generate
xcodebuild -project Aviary.xcodeproj -scheme Aviary -derivedDataPath .build/xcode CODE_SIGN_IDENTITY=- \
  -skipPackagePluginValidation -destination platform=macOS \
  -only-testing:AviaryAppTests/DocumentationPicturesTests test
for f in .build/render/docs-*.png; do
  pngquant --quality 80-98 --speed 1 --strip --force --output "docs/images/$(basename "$f" | sed 's/^docs-//')" "$f"
done
```

The test is [`DocumentationPicturesTests.swift`](../../apps/Aviary/Tests/AviaryAppTests/DocumentationPicturesTests.swift), and the
version beside the name of the app is a value in it. Look at each picture before you commit it.

## Rules here

- Each picture is below 400 KB.
- No picture of a real project, and no other window in it.
