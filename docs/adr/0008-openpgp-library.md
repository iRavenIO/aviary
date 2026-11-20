# ADR 0008: an OpenPGP library for the Ubuntu image check

Date: 20 November 2026. Status: accepted by the owner on 20 November 2026. Decided by: Kousha Ghodsizad.

## Context

Spec 8.3 step 1 has `avx-imagebuilder` download the Ubuntu 24.04 cloud image and check it against the release's signed `SHA256SUMS`. The signature is a detached OpenPGP signature, so the image builder must read OpenPGP keys and signatures.

Spec 15.2 lists the packages Aviary may use and has no OpenPGP package. It also says that adding a dependency needs an ADR.

Spike 1 wrote the signing key's fingerprint from memory. That is not good enough for the product.

## Options considered

| Option | For | Against |
|---|---|---|
| `github.com/ProtonMail/go-crypto` | Gives the signature check that 8.3 step 1 asks for | A new dependency to pin and keep up to date |
| `golang.org/x/crypto/openpgp` | Comes from the Go project | Deprecated (M1 plan, Q4), so it would need replacing later; still a new dependency and an ADR |
| A SHA-256 of the image pinned in the app, with no signature check | No new dependency | Falls short of 8.3 step 1, which asks for the signed `SHA256SUMS` |

## Decision

`avx-imagebuilder` uses `github.com/ProtonMail/go-crypto` to check the detached signature of `SHA256SUMS`, and then the image's SHA-256 against its line in that file.

- The check uses only the Ubuntu cloud image signing key carried in the app (`imagebuilder/keys/`). No key server is asked at run time.
- The owner confirms the key's fingerprint against Ubuntu's own page before approval point D1 of the M1 plan. The value written from memory in spike 1 is not used until then.
- The image comes from a dated release folder pinned in the app and changed only by a commit.
- A download counts as verified only after both the signature and the checksum pass.

## Consequences

- `imagebuilder/go.mod` gains the module, pinned in `go.sum` (spec 15.2). Its version and licence are to be confirmed at D1, when the module is fetched.
- Spec 15.2's dependency table is read together with this record.
- The signature check is done before any part of the image is parsed, which matters because the image builder runs without a sandbox in M1 (M1 plan, Q16).
- A new Ubuntu signing key, or a move to another release folder, is a commit that a person reviews, not a change the app makes on its own.
