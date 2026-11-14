// Command avx-imagebuilder is a placeholder that prints its name and version.
package main

import (
	"fmt"
	"io"
	"os"
)

const (
	name    = "avx-imagebuilder"
	version = "0.0.0"
)

func banner() string {
	return name + " " + version
}

func run(w io.Writer) int {
	if _, err := fmt.Fprintln(w, banner()); err != nil {
		return 1
	}
	return 0
}

func main() {
	os.Exit(run(os.Stdout))
}
