# Credentials

Holds the secrets of Aviary and hands out placeholders. A run VM holds only a placeholder; the gateway
swaps
it for the real value outside the VM. It is the library `AviaryCredentials`.

## What is here

| Files | Job |
|---|---|
| `Slot.swift` | The name of a credential slot, checked before use |
| `KeyGrants.swift` | The answers "always for this project" about a key |
| `SSHKeyStore.swift` | The chosen SSH key: its file, its public half, its passphrase in the Keychain |
| `KeyUse.swift` | The variable and the projects of a key of the person |
| `Secret.swift` | A secret value that cannot be printed or encoded |
| `SecretStore.swift`, `KeychainSecretStore.swift` | Where secrets live: the login Keychain, or memory in tests |
| `CredentialStore.swift` | The database record and the secret of a slot, kept consistent |
| `Placeholders.swift` | The stand-in values the VM sees |
| `HostKeychainLink.swift` | A Keychain item that a sign-in way may link to |
| `BrowserSecretStore.swift` | Passwords typed in the agent browser |
| `KeychainSealKeyStore.swift` | The keys that seal the local log |
| `KeychainPlaceKeyStore.swift` | The keys of the clusters that the person added |
| `KeychainSealMarkStore.swift` | The marks of the newest sealed heads, one item for each data folder |
| `KeychainServerPolicyMarkStore.swift` | The highest policy version taken from each server ([ADR 0015](../../../docs/adr/0015-policy-from-the-server.md)) |
| [`Tests/`](Tests/README.md) | Tests |

## How to use it

```swift
let slot = try SlotName(name)
store = CredentialStore(database: database, secrets: secrets)
```

Both lines come from the tests.

## Depends on / used by

- Uses `AviaryConfig`, `AviaryKit`, `AviaryStorage`, GRDB, and the Security framework.
- Used by `AviaryGateway`, `AviaryRuns` and the daemon.

## Rules here

- A real secret never enters the VM, a log or a database row.
- A root other than the real one gets its own Keychain service prefix, so a test or trial cannot read
  or change the slots of the real root.
- The real root and the exact preview root (`~/.aviary-preview`) may also read the sign-in that another
    program keeps in the Keychain of this Mac.
- See [ADR 0009](../../../docs/adr/0009-agent-browser-cookies-in-gateway.md) for what is kept in the
  gateway for the agent browser.

## Tests

From the repository root:

```sh
swift test --filter '^AviaryCredentialsTests\.'
```
