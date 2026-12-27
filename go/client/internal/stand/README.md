# stand

A place for the tests of [`go/client`](../../README.md): one run, in memory, behind an HTTPS server of the test. It
answers in the forms of [`api/run/v1`](../../../../api/run/v1/README.md), opens the sealed secrets with a key of its
own, and signs with the test keys of `tests/fixtures/record-vectors`, which are no secret.

A test sets the members of `Place` to make it lie, cut a connection, or lose an answer:

```go
p := stand.New(t, "../../tests/fixtures")
p.Lost = true                // the first answer to each change gets lost
file := p.File(p.Core)       // the file of a person who pinned this core
```

`stand.go` has the calls and `live.go` a log and a program that repeats what is typed. It runs no program and keeps nothing. It is tested by the tests that use it:
`cd go/client && GOWORK=off go test ./...`.
