# lib

Shell functions that other scripts load with `source`. Nothing here runs on its own.

## What is here

| Path | Content |
|---|---|
| `sign-app.sh` | `sign_app_copy <built app> <staging folder> <identity> <bundle id>` and its helpers |

`sign_app_copy` removes the staging folder, copies the app without extended attributes, signs every
Mach-O file inside (hardened runtime, secure timestamp), signs the app last and verifies the
result. It drops the `get-task-allow` entitlement, which Apple's notary service refuses.

## How to use it

The caller runs with `set -euo pipefail` and defines `say` before it calls the function. This is
the call in [`make-dmg.sh`](../make-dmg.sh):

```sh
. "$repo/scripts/lib/sign-app.sh"
sign_app_copy "$built" "$staging" "$app_identity" "$bundle_id"
```

## Depends on / used by

- Used by [`make-dmg.sh`](../make-dmg.sh).
- [`make-package.sh`](../make-package.sh) holds its own copy of the same signing logic.

## Rules here

- Keep the two copies of the signing logic alike, so the package and the disk image sign the app
  the same way.
- It needs a Developer ID Application identity in the login Keychain.
