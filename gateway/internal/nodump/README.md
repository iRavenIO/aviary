# nodump

Keeps the memory of a helper that holds a key out of core files and, on Linux, out of reach of other processes of its user.
`av-injector` and `av-line` call `Set` in a keeper pod before they have a key.

```sh
cd gateway && GOWORK=off go vet ./internal/nodump   # what it does is tested in cmd/av-injector/memory_linux_test.go
```
