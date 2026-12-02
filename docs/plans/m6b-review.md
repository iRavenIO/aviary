# M6 part b, first wave: review

Read only review of the files named in `docs/plans/m6b-plan.md`, ruling P3 first. Nothing was built or run.

## Findings

| Id | Severity | File:line | What fails and how | Proposed fix |
|---|---|---|---|---|
| R-1 | Medium | `scripts/install-preview.sh:34` (`rm -rf "$target"`) and `:36` (`ln -sfn`) | The script removes any existing `~/Applications/Aviary.app` and repoints any existing `~/.local/bin/aviary` link, including a link that targets a real install's wrapper (`~/.aviary/bin/aviary`). Only a regular file at the link path is protected (line 24). A real Aviary installed later by the same name is deleted without a word. | Refuse to replace the app unless its `Info.plist` marks it as a preview build, and refuse to repoint a link whose target is not already `$wrapper`. |
| R-2 | Medium | `apps/Aviary/Features/Review/ReviewPage.swift:32` | The list refreshes only when `model.runs` changes. Apply, Undo or Discard in the Review window changes no run, so a page that stays open keeps showing the old state ("Pending" after an apply) until a run changes or the person leaves the page and returns. | Refresh also when the Review window reports a change (or on a slow timer while the page is visible), and on `scenePhase` becoming active. |
| R-3 | Medium | `apps/Aviary/Features/Setup/SetupWindow.swift:107-118` (`SetupLauncher`) | The launch task is attached to the main window's content, so it runs every time that window appears, not once per launch. Closing the main window and reopening it from the Dock opens Setup again, and the "Open Images" and "Open Settings" buttons call `openWindow(id: main)`, which can re-trigger it. It also opens at every launch while the command-link step is not done, which a person who never wants `aviary` on the PATH cannot clear. | Keep a launch-only flag (a static or a field of `SetupModel`) so the window opens once per process, and let the command step not count towards the automatic open. |
| R-4 | Low | `apps/Aviary/Core/Sources/CredentialsModel.swift:71-75, 78-102` | While a save is in flight, `open(_:)` is not blocked and Cancel is not disabled. If the person opens the other form during the call, a success then sets `choice = nil` and closes the new form, and any secret typed into it stays in `secret` (hidden, not cleared) until the next `open`. | Make `open` a no-op while `isBusy`, and disable Cancel and the chooser buttons while busy. |
| R-5 | Low | `apps/Aviary/Core/Sources/CredentialsModel.swift:80` and `Features/Settings/CredentialsSection.swift:93` | The trimmed `typed` String and the SecureField's own copy cannot be wiped; they live until the model is freed. The field is not cleared when the person leaves the page or closes the window with text typed in, so an unsaved token stays in memory while that view lives. Not a leak to disk, log or pasteboard. | Clear `secret` in `.onDisappear` of the section and when the app resigns active. Document that the String copy cannot be wiped. |
| R-6 | Low | `apps/Aviary/Core/Sources/ReviewListModel.swift:83-97` | One serial daemon call per ended run on every change of `model.runs`. With a long history and a slow or stopped daemon each call can wait for the client timeout, so the page stays empty for a long time, and each runs change cancels and restarts the whole pass. | Fetch the sets in a bounded group, or keep the last results and only ask again for runs whose state changed. |
| R-7 | Low | `apps/Aviary/Core/Sources/SetupModel.swift:85` | A failed `listCredentials` is swallowed with `try?`; the credential step then keeps its old value (or shows "not done" on a first failure), so Setup can open at launch although a credential is stored. | Keep `credentials` nil on failure but show a "could not check" sentence for that step. |

## Ruling P3 and P2: checked and sound

- The request matches P2 exactly. Subscription: slot `anthropic`, header `authorization`, format `Bearer {secret}`, host `api.anthropic.com`. API key: header `x-api-key`, format `{secret}`, same host. Both use kind `header`, as the CLI does (`cli/aviary/CredentialCommand.swift:134-140`). The label differs from the CLI default (slot name) and `placeholderPrefix` is nil, so the daemon default `avx_ph_` applies. Tests cover both requests.
- The secret is cleared from the field before the call, so a throw, a timeout or a closed view cannot leave it in `secret`. The bytes are wiped in `defer` on both paths.
- The secret is not in an error text: only `AviaryError.message` is shown, with the typed value replaced, and any other error becomes a fixed sentence. Nothing logs it. It is not stored in `UserDefaults` or a file. It is never read back; the list type carries `hasSecret` only.
- The only pasteboard write is the fixed command `claude setup-token`, never the secret.
- `setCredential` and `removeCredential` use `retry: false`, so a failed send is not repeated.
- A `Task` started by Save keeps the model alive if the page is left, so the call finishes and the bytes are still wiped.
- Confirm-before-remove works: `confirmRemove` does nothing unless `askRemove` ran.

## Other things checked and found sound

- Info tab: `RunInfoRows` is pure, with an empty or missing field giving no row; the tab bar state is local; Timeline and Network show one sentence.
- Review page: empty list shows the empty message; a failed call keeps the earlier row; `ChangeStatus` has a case for every `ReviewListState` word; the window id and value match the Runs chip.
- Setup window: its refresh loop is a task of the window and ends when the window closes. `resolves` accepts only a symbolic link whose target is the wrapper. The launch path is skipped under the test host (`XCTestConfigurationFilePath`).
- Tests: `CredentialsModelTests`, `SetupModelTests` and the other new tests use a fake client or a temporary folder. None reads or writes `~/.aviary`, `~/.aviary-preview`, `~/.local/bin` or the Keychain. The only real-home read is in `AviaryApp.init` (the link path, read only), which is outside tests.
- `install-preview.sh` never names `~/.aviary` or `~/Library/Application Support/Aviary`; its staging folder is its own, and it starts nothing. The wrapper path it links matches `CommandWrapper.location` under the preview root.
