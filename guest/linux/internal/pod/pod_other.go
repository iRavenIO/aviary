//go:build !linux

package pod

import (
	"fmt"
	"io"
)

func notHere(errOut io.Writer) int {
	_, _ = fmt.Fprintln(errOut, "aviary-guest: the pod mode needs Linux")
	return 1
}

// Init is process 1 of a container, which only Linux has.
func Init(errOut io.Writer) int { return notHere(errOut) }

// RunGuest needs a container too.
func RunGuest(_ string, errOut io.Writer) int { return notHere(errOut) }

// RunFiles needs a container too.
func RunFiles(bool) int { return 1 }

// Launch gives up rights that only Linux has.
func Launch() int { return 1 }
