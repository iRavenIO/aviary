# Tests

`AviaryAccountTests/` holds the tests of the [package](../README.md).

| File | What it holds |
|---|---|
| `AviaryAccountTests/StandInServer.swift` | A stand-in server on 127.0.0.1 with switches |
| `AviaryAccountTests/Fakes.swift` | A fake Keychain, daemon, browser and clock |
| `AviaryAccountTests/SignInTests.swift` | Sign-in, registration, leaving and the boundaries |
| `AviaryAccountTests/PolicyTests.swift` | The policy route and the repeated fetch |

No test touches the real Keychain or `~/.aviary`.

```sh
cd shared/AviaryAccount && ../../scripts/timed.sh 10 ../../.build/logs/account-test.log swift test
```
