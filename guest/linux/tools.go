//go:build tools

// Package tools pins modules that later M1 tasks import (plan task 24, approval point D1).
// The build tag keeps this file out of every build; go mod tidy still reads it, so the
// pins stay in go.mod and go.sum. Remove a line once real code imports that module.
package tools

import (
	// Guest vsock listener, plan task 26.
	_ "github.com/mdlayher/vsock"
)
