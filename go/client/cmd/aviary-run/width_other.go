//go:build !darwin && !linux

package main

import "io"

// width is not known here, so a long line is not broken.
var width = func(io.Writer) int { return 0 }
