# Settings

The Settings page: sign-in, credentials, data, and every configuration key.

## What is here

| File | Content |
|---|---|
| `SettingsPage.swift` | The page and its tabs |
| `AccountSection.swift` | The optional account: server, sign-in forms, policy in force, when it was last asked for, "Check now" |
| `AllSettingsSection.swift` | Every policy or preference key |
| `PlacesSection.swift` | The clusters that runs can go to: add one with its place file, or remove one |
| `SSHKeySection.swift` | The one SSH key that runs may use |
| `KeysSection.swift` | The keys of the person: add, list, replace, remove |
| `CredentialsSection.swift` | Stored credentials, grouped |
| `SignInTerminal.swift` | The terminal of a sign-in setup command |
| `BrowserSection.swift` | Sign-ins the agent's browser keeps |
| `ClaudeDesktopSection.swift` | The switch for Claude Desktop |
| `DataSection.swift` | Ended runs and the space they use |
| `LogMarksSection.swift` | Whether the log holds its newest seal, and the way on after a restore |
| `PasswordSection.swift` | How long one password is good |

## How to use it

Build and open the app from the repository root; see [the app's README](../../README.md).

```sh
make app
```

## Depends on / used by

Views only. The data and the words come from [`AviaryAppCore`](../../Core/Sources/README.md):
`AllSettingsModel`, `CredentialsModel`, `BrowserSignInsModel`, `ClaudeDesktopModel`.
Shared views come from [`AviaryDesignSystem`](../../DesignSystem/README.md). The app target and
the render tests compile this folder (see [`project.yml`](../../../../project.yml)).

## Rules here

- Text from a run, a VM or a file is shown as plain text.
- A view keeps no rule of its own that a Core model can hold and test.
- Every page is one column of cards, at most 720 points wide (`SettingsLayout`).
- A key that a policy locks says who set it and that it cannot be changed here.
- A secret typed in the app is never shown back.
- A key's title, group and help come from the schemas.

## Tests

```sh
make test-xcode
```

Render suites in `apps/Aviary/Tests/AviaryAppTests`: `SettingsRenderTests`,
`AllSettingsRenderTests`, `SignInFileWayRenderTests`, `ClaudeDesktopRenderTests`,
`FirstTestFixesRenderTests` (each tab), `D3PagesRenderTests`.
They write pictures to `.build/render/`.
