# Context

The Context page: the MCP servers (tool servers for an agent) of this Mac and of a project.

## What is here

| File | Content |
|---|---|
| `ContextPage.swift` | The title row and the server lists |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`ContextPageModel`.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- The page says what each way (Off, Copy, Connect) does, under the servers.
- A view keeps no rule of its own that a Core model can hold and test.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `ContextRenderTests`.
They write pictures to `.build/render/`.
