# terminal-filter

What a program of a run prints, and what of it may reach a person's terminal.

## What is here

| File | What it is |
|---|---|
| `cases.json` | A list of cases: `name`, `input` and `expected`, both as bytes in hexadecimal |

## How it is used

Two filters have the same rules and read these cases: `TerminalFilter` of `shared/AviaryKit` for a run on a Mac, and `Screen` of
`go/client` for a run on a cluster. Each runs every case as one piece and byte by byte, and the result must be the same.

```sh
swift test --filter TerminalFilterTests
cd go/client && GOWORK=off go test -run TestScreen .
```

## Rules

- The cases are written by hand. A new rule of one filter needs its case here, and then the other filter needs the rule too.
- A case is small. What needs thousands of bytes, such as the limit of 4,096 held bytes, stands in the tests themselves.
