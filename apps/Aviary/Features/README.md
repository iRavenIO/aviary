# Features

The screens of the Mac app, one folder per page or window. The views read the models of
[`Core`](../Core/README.md) and use the [design system](../DesignSystem/README.md).

## What is here

| Folder | Screen |
|---|---|
| [`Shell/`](Shell/README.md) | Frame of the main window |
| [`Sidebar/`](Sidebar/README.md) | Sidebar |
| [`MenuBar/`](MenuBar/README.md) | Menu bar panels |
| [`Setup/`](Setup/README.md) | First-launch setup |
| [`Dashboard/`](Dashboard/README.md) | Dashboard |
| [`Runs/`](Runs/README.md) | Runs and one run's tabs |
| [`Review/`](Review/README.md) | Review of changes |
| [`Activity/`](Activity/README.md) | Activity |
| [`AllNetwork/`](AllNetwork/README.md) | Network of all runs |
| [`Context/`](Context/README.md) | Context |
| [`Memory/`](Memory/README.md) | Memory |
| [`Images/`](Images/README.md) | Images |
| [`Settings/`](Settings/README.md) | Settings |

## Depends on / used by

The files import `AviaryAppCore`, `AviaryDesignSystem` and `AviaryKit`. The folder is a source of
the app target and of the test target `AviaryAppTests` ([`project.yml`](../../../project.yml)).

## Tests

The render tests are in [`Tests/`](../Tests/README.md). Run them with `make test-xcode`.
