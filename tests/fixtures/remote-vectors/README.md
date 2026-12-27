# remote-vectors

The frames between the daemon of a Mac and `av-remote`, for tests on both sides. The protocol is in
[`SPEC.md`](../../../go/client/internal/remote/SPEC.md).

`messages.json` is a list:

| Member | Meaning |
|---|---|
| `name` | What the case is about |
| `from` | `daemon` or `helper` |
| `hex` | The whole frame, with its length |
| `message` | The text in the frame. It is missing when the frame is cut or its text is no UTF-8 |
| `refused` | `true`: a reader must take it for a fault. Missing: it must read it, and written again it is the same frame |

A side that writes the members in another order or escapes text in another way is right as well: compare what was read.

## How to change it

Change the samples in `go/client/internal/remote/vectors_test.go`, then:

```sh
cd go/client && GOWORK=off go test -run Vectors ./internal/remote -write
```

Without `-write` the test fails when the file and the code differ. No value in it is a real key or secret.
