# `sign`

What goes over the channel `sign` of the Mac line: one question of a run for a signature with an SSH key of its person, and one
answer ([ADR 0025](../../../docs/adr/0025-the-mac-line.md)). [`go/keeper`](../../keeper/README.md) asks and
[`go/client`](../../client/README.md) answers.

| File | What it does |
|---|---|
| `sign.go` | `Ask` and `Answer`, with their limits, and `Server.Proves` |
| `ssh.go` | The messages of an SSH agent: what a signature is for, and whether a server signed a connection |

## Rules here

- The Mac reads a question as the word of somebody it does not trust. What a signature is for comes out of the text that is
  signed, never from a member beside it.
- A text whose use is not known gets no signature: it could be the sign-in to another place. Known are a connection
  (`ssh-connection` with a public key) and a signature of Git (`SSHSIG` for `git`).
- The name of a server is told. Only its key and its signature over the connection are checked.
- No dependency: the signatures of a server are checked with Go's own library.

## How to test

```sh
cd go/line && go test ./sign && go test ./sign -fuzz FuzzAsk -fuzztime 30s
```
