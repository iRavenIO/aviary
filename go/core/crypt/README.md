# crypt

All the encryption of the core's store, in one small package: AES-256-GCM of Go's standard library, contents in
chunks, and keys that wrap keys. Nothing else in [`go/core`](../README.md) calls a cipher.

## How it works

```
installation's key  --wraps-->  key of a run  --wraps-->  key of one content  --encrypts-->  its chunks
```

| Name | Does |
|---|---|
| `NewWriter`, `NewReader` | Encrypt and decrypt a content of any size, in chunks of 64 KiB |
| `Key.Wrap`, `Key.Unwrap` | Encrypt a small secret and bind it to a text that says what it is |
| `NewKey`, `OpenKey` | Make and take a key of 32 bytes |

```go
w, contentKey, err := crypt.NewWriter(file)
_, err = io.Copy(w, content)
err = w.Close()                                  // without it no reader takes the content
wrapped := runKey.Wrap(contentKey, "object "+id) // keep this beside the file
```

## Rules here

- **A nonce is never used twice under one key.** `NewWriter` makes the key of a content itself, so a writing that
  is done again, also after a crash or a restore, has another key. Inside a content the nonce counts the chunks.
  A wrapping has a nonce of 96 bits by chance, and a key wraps far fewer than 2^32 times.
- The chunks are the STREAM construction in the form of the [age](https://age-encryption.org/v1) format. The last
  chunk is marked, so a content that was cut at the border of a chunk does not open.
- `Reader` gives no byte that was not checked. Only `io.EOF` says that the content was whole.
- No key is written, shown or put into an error here.

## Depends on / used by

- The standard library only. [`go/core`](../README.md) uses it for the store and for backups.

## Tests

```sh
cd go/core && GOWORK=off go test ./crypt/
GOWORK=off go test -run '^$' -fuzz FuzzReader -fuzztime 30s ./crypt/
```
