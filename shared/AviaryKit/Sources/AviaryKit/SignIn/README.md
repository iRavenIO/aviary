# SignIn

Finds a sign-in token in what a setup command prints in a terminal.

## What is here

| File | Content |
|---|---|
| `TokenCapture.swift` | Takes chunks of any split and drops control codes |

## How to use it

```swift
// `prefix` is how the token of this provider starts.
let reader = SignInTokenReader(tokenPrefix: prefix)
```

## Depends on / used by

Used by `aviary sign-in` and the app's sign-in setup.

## Rules here

- A token is a secret: never print or log it.

## Tests

```sh
swift test --filter AviaryKitTests
```
