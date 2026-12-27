# Terminal

How the command writes to the terminal and reads keys.

## What is here

| File | Content |
|---|---|
| `TerminalStyle.swift` | Decides between styled and plain output; the named colours and the cursor sequences |
| `Lines.swift` | Errors, Aviary's own lines, empty lists and verdicts, with the next step to take |
| `TextTable.swift, TextWidth.swift` | Column tables and the width of text |
| `Progress.swift` | Progress views |
| `Forms.swift` | Keys and screen of a form |
| `Home.swift` | What `aviary` with no words shows |

## How to use it

Run the command with no words in a terminal to see the home screen:

```sh
~/.aviary-preview/bin/aviary
```

## Depends on / used by

Part of the `aviary` target ([`Package.swift`](../../../Package.swift)). See
[the command's README](../README.md).

## Rules here

- A pipe gets plain text with no colour and no cursor movement.
- Only the 16 named colours of the terminal, and always a word beside a colour.
- An error goes through `printError`, a line about a run through `printNote`. The output of an agent goes
  through neither.
- The clock of a progress view is injected, so no test sleeps.

## Tests

```sh
swift test --filter AviaryCLITests
```
