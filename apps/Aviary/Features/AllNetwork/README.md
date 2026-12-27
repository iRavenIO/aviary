# AllNetwork

The Network page: the hosts that the runs of all agents reached, and what was blocked.

## What is here

| File | Content |
|---|---|
| `AllNetworkPage.swift` | The page: title, map, filters and the table of hosts |
| `HostRow.swift` | The columns of the table, its head, and one host with a small timeline |
| `HostDetailSheet.swift` | All requests of one host, opened by a click |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`AllNetworkModel`, `HostRequestsModel`.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- Each column has one width, so the rows of the lazy table line up. A narrow page leaves out
  Activity, then Down, up, then Runs (`HostColumn.dropOrder`).
- A view keeps no rule of its own that a Core model can hold and test.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `AllNetworkRenderTests`.
They write pictures to `.build/render/`.
