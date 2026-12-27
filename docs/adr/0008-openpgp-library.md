# ADR 0008: an OpenPGP library for the Ubuntu image check

Status: accepted.

## Context

The builder downloads the Ubuntu 24.04 cloud image and checks it against the release's signed `SHA256SUMS`. The signature is a detached OpenPGP signature, so the image builder must read OpenPGP keys and signatures.

Adding a dependency needs a decision record, and there was no OpenPGP package among the dependencies.

A fingerprint written from memory is not good enough for the product.

## Options considered

| Option | For | Against |
|---|---|---|
| `github.com/ProtonMail/go-crypto` | Gives the signature check that the signed `SHA256SUMS` needs | A new dependency to pin and keep up to date |
| `golang.org/x/crypto/openpgp` | Comes from the Go project | Deprecated, so it would need replacing later; still a new dependency and an ADR |
| A SHA-256 of the image pinned in the app, with no signature check | No new dependency | Does not use the signature that Ubuntu gives; each new image needs a new app |

## Decision

`avx-imagebuilder` uses `github.com/ProtonMail/go-crypto` to check the detached signature of `SHA256SUMS`, and then the image's SHA-256 against its line in that file.

- The check uses only the Ubuntu cloud image signing key carried in the app (`imagebuilder/keys/`). No key server is asked at run time.
- The key's fingerprint is confirmed against Ubuntu's own page before it is used.
- The image comes from a dated release folder pinned in the app and changed only by a commit.
- A download counts as verified only after both the signature and the checksum pass.

## Consequences

- `imagebuilder/go.mod` gains the module, pinned in `go.sum`. Its version and licence were confirmed when it was added; see the next section.
- The signature check is done before any part of the image is parsed, so a changed image never reaches the parser. The image builder also runs in a sandbox.
- A new Ubuntu signing key, or a move to another release folder, is a commit that a person reviews, not a change the app makes on its own.

## Confirmed when it was added

The library and the key are stored in the repository.

### The library

| Item | Value |
|---|---|
| Module path | `github.com/ProtonMail/go-crypto` |
| Version | `v1.5.2`, the newest release on `proxy.golang.org` that day (not the `-proton` builds) |
| Licence | BSD 3-Clause (`LICENSE`, copyright The Go Authors), with the Go `PATENTS` grant |
| Pulled in with it | `github.com/cloudflare/circl` v1.6.3 (BSD 3-Clause) and `golang.org/x/crypto` |

The image builder imports the `openpgp` package.

### The key

| Item | Value |
|---|---|
| Name | `UEC Image Automatic Signing Key <cdimage@ubuntu.com>` |
| Type | RSA 4096, created 15 September 2009, no expiry date |
| Fingerprint | `D2EB 4462 6FDD C30B 513D 5BB7 1A5D 6C4C 7DB8 7C81` |
| Stored as | `imagebuilder/keys/ubuntu-cloud-images.asc`, ASCII armour, 1,676 bytes, SHA-256 `eeeb61bb664e93693af0f9a2ac5f17d6c1c1a7f96939a85a4252031cf729cd77` |

The stored key is a minimal export: the public key, its one user ID and its newest self-signature (made 28 August 2025, SHA-512). The keyserver copy also held an older self-signature from 2009 and two certifications by other people's keys; they are left out.

### Sources and checks

1. Ubuntu's page `https://wiki.ubuntu.com/SecurityTeam/FAQ` names this fingerprint. It was read through a page fetch that summarised the text, so it was treated as a claim to check.
2. The key was fetched over HTTPS from `keyserver.ubuntu.com` by its full fingerprint. Its fingerprint was computed twice, with GnuPG 2.5.22 (in a temporary keyring) and with `go-crypto` v1.5.2. Both gave the value above, which equals the value from source 1.
3. Independent check: `SHA256SUMS` and `SHA256SUMS.gpg` were fetched from `https://cloud-images.ubuntu.com/releases/noble/release-20261017/`. The detached signature is good and was made by this key on 17 October 2026, by both GnuPG and `go-crypto`, and again with the stored minimal key. With one byte of `SHA256SUMS` changed, the check fails. A good signature from this key over Ubuntu's own published file shows it is the key Ubuntu signs cloud images with.
4. The `SHA256SUMS` line for `ubuntu-24.04-server-cloudimg-arm64.img` is `50e24e1fb79e89116e939d90aa7738f7af48c442fa1bc2510131e0b39c50348e`, the value pinned.

