# tools

A `go.mod` that pins `controller-gen` (Apache-2.0), the generator of [`go/kinds`](../README.md). It stands apart
so that a program that uses the kinds does not get the packages of the generator.

```sh
cd go/kinds && GOWORK=off go tool -modfile=tools/go.mod controller-gen --version
```

For a newer one, change the version here, run `GOWORK=off go mod tidy` in this folder and `go generate .` in
`go/kinds`.
