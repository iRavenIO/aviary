# AviaryAccount

The account of the app at a server of Aviary, without screens. The app will use it for sign-in,
registration and for fetching the server's policy. It is a Swift package of its own, so it builds
and is tested apart from the rest.

## Files

| File | What it does |
|---|---|
| `Sources/AviaryAccount/Account.swift` | `Account`: sign-in, second factor, web sign-in, registration, sign-out, deletion |
| `Sources/AviaryAccount/AccountServer.swift` | The address (https only) and the client id, both from outside |
| `Sources/AviaryAccount/SignInMethods.swift` | What the app shows from what the server offers |
| `Sources/AviaryAccount/SignOutNotes.swift` | Remembers a sign-out that the Keychain did not let finish |
| `Sources/AviaryAccount/DisplayName.swift` | Makes a name from the server safe to show |
| `Sources/AviaryAccount/AccountProblem.swift` | Every error, with what a person can do |
| `Sources/AviaryAccount/Concealed.swift` | A password or code that no print shows |
| `Sources/AviaryAccount/Policy.swift` | The policy route and `PolicyReceiver`, which the daemon side implements |
| `Sources/AviaryAccount/PolicySync.swift` | Fetches when started, every 15 minutes and after a wake; sooner after a failure or while no document can be read |
| `Sources/AviaryAccount/PolicyOutbox.swift` | Repeats a call the daemon did not keep, never an older one after a newer |
| `Tests/AviaryAccountTests/` | Tests, with a stand-in server on 127.0.0.1 and a fake Keychain |

## Use

```swift
let server = AccountServer(address: address, clientID: clientID)!
let account = Account(server: server, policy: daemonReceiver)
try await account.start()                       // at each start of the app
let offer = try await account.offer()           // the ways to show, and who may register
let result = try await account.signIn(email: email, password: Concealed(password))
```

## Depends on

`odin-swift`, pinned to an exact version. Its own Keychain store is not used: it writes the data protection keychain, which an app without
a keychain access group cannot use. A signed program without the group gets -34018.

## Where the session is kept

`SessionKeychain` keeps the refresh token in the login keychain.

- Service: `com.iraven.aviary.account`, with `.preview` for another folder than `~/.aviary`.
- Account name: `<client id>@<server address>`.
- It asks for `WhenUnlockedThisDeviceOnly` and no synchronisation. The login keychain does not
  synchronise this item, but it ignores the accessibility: the item can be read while the keychain is
  unlocked, and it goes into backups of the Mac, encrypted with the login password.
- Who can read it: the program that made it, told by its code signature. macOS asks the person for any
  other program.
- A sign-out that the keychain does not let finish is noted in the app's preferences (names only, no
  secret). The next start signs nobody in and removes the session then.
- A keychain that is locked, refuses or does not answer is an error, never "signed out".

The test against the real Keychain runs only on request:
`AVIARY_KEYCHAIN_ROUND_TRIP=1 swift test --filter roundTrip`. It removes what it makes.

The app depends on it (`apps/Aviary/App/AccountAdapter.swift`).

## Rules

- No message, log line or description holds a password, a code or a token, or any text of the server.
- "No policy" is only what the server says with 204, or with 404 and the code `document_unknown`. Any other 404 means that the
  server has no documents (older than Odin 0.6.0). That and every other failed fetch is reported as a failure.
- An account is made only where registration is open. The server answers a registration that it does not take like one that it
  takes, so the app asks first and sends no address and no password. An invitation is opened in a browser.
- A policy is at most 1 MiB.
- The policy is asked for with the `ETag` of the last answer, and only while the daemon holds a
  document. A 304, no answer and a fault hand over no document, so they lift no rule.
- The first question after a start of the app or a wake waits up to 5 seconds, and the repeats move
  by up to 10 percent. A sign-in and "Check now" do not wait.
- The daemon is told to forget before the server is told of a sign-out, and when a start finds no session.
- A release build takes https only. A plain `http` address on 127.0.0.1 exists in debug builds, for the tests.

## Test

```sh
cd shared/AviaryAccount && ../../scripts/timed.sh 10 ../../.build/logs/account-test.log swift test
```

## Not finished

- No screens here; the app has them (`apps/Aviary`).
- Shown are address with password and Apple, each when the server offers it. Nothing else.
- A provider sign-in opens the server's sign-in page: a native app cannot name the provider.
- The account ran against a real Odin 0.5.3 on one Mac, with made-up people. That release has no documents,
  so the policy ran against a development build of Odin only. The sign-in with Apple, and the Keychain with a real server, were not tried.
