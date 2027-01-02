//go:build !darwin && !linux

package main

import (
	"io"
	"os"
)

// width is not known here, so a long line is not broken.
var width = func(io.Writer) int { return 0 }

func size(*os.File) (columns, rows int) { return 0, 0 }

var resizes []os.Signal
