// Command aviary-it-x86-hello is the x86-64 Linux test program of the integration scenarios
// rosetta and run-rosetta. The runner builds it with
// GOOS=linux GOARCH=amd64, so nothing is downloaded. Inside a VM it runs only when Rosetta is
// registered for x86-64 binaries. Under the name uname it prints the machine the kernel names,
// as `uname -m` does, for a container image that holds nothing else.
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
)

func main() {
	if filepath.Base(os.Args[0]) == "uname" {
		var name syscall.Utsname
		if err := syscall.Uname(&name); err != nil {
			fmt.Fprintln(os.Stderr, "uname:", err)
			os.Exit(1)
		}
		for _, c := range name.Machine {
			if c == 0 {
				break
			}
			fmt.Printf("%c", rune(c))
		}
		fmt.Println()
		return
	}
	fmt.Printf("aviary-it-x86-hello %s/%s\n", runtime.GOOS, runtime.GOARCH)
}
