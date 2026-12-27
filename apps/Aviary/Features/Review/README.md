# Review

The Review page and the Review window: the files a finished run changed, to apply or discard.

## What is here

| File | Content |
|---|---|
| `ReviewPage.swift` | The sidebar page: what waits for you, what still runs, what was decided |
| `ReviewWindow.swift` | The window of one run |
| `ReviewTreePanel.swift` | The file tree with three-state tick boxes |
| `DiffFileView.swift` | One file's diff, also used by the run tabs, and `DiffNote`, a sentence in its place |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`ReviewListModel`, `ReviewModel`, `ReviewFileTree`, `DiffRows`, `ReviewURL`.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- A name from a run never stands bare in a sentence of the app: `ReviewText.quoted` puts it in
  quotation marks it cannot leave. A character that draws nothing is a marker (`ReviewText.safe`).
- What is not on screen is counted, with a way to it: long lines go on below, a cut diff, ticked
  files the filter hides and files that could not be listed each have a sentence (`ReviewNotes`).
- Apply answers to Command and Return, never to Return alone. Discard has no key.
- A view keeps no rule of its own that a Core model can hold and test.
- The diff has the width. The file tree takes at most 280 pt, folds away under 700 and alone holds the
  tick boxes; the head of a file shows the whole name and says what is not ticked.
- In the list the whole row opens the review; its button says so and is the way for the keyboard.
- The URL `aviary://review/<run-id>` opens the window of one run.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `ReviewRenderTests`, `ReviewDesignRenderTests`, `D3PagesRenderTests`.
They write pictures to `.build/render/`.
