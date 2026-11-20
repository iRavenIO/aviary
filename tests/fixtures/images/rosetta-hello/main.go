// Command aviary-it-x86-hello is the x86-64 Linux test program of the rosetta integration
// scenario (plan task 20, ruling Q11). The runner builds it with GOOS=linux GOARCH=amd64, so
// nothing is downloaded. Inside a VM it runs only when Rosetta is registered for x86-64
// binaries.
package main

import (
	"fmt"
	"runtime"
)

func main() {
	fmt.Printf("aviary-it-x86-hello %s/%s\n", runtime.GOOS, runtime.GOARCH)
}
