# Tests

Tests of slots, secrets, placeholders and the stores. They test [`Credentials`](../README.md).

## What is here

| Files | What they cover |
|---|---|
| `AviaryCredentialsTests/*StoreTests.swift` | Keeping the database and the secret together |
| `AviaryCredentialsTests/SecretTests.swift`, `SlotTests.swift`, `PlaceholderTests.swift` | Values and names |
| `AviaryCredentialsTests/CredentialCleanupTests.swift` | Clean-up and the scope of a test root |
| `AviaryCredentialsTests/HostKeychainLinkTests.swift` | Linked Keychain items |

## Depends on / used by

- The test target `AviaryCredentialsTests` in [`Package.swift`](../../../../Package.swift).

## Rules here

- No test may read or change a real secret.
- Use a fake secret store and a temporary root.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryCredentialsTests\.'
```
