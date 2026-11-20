//go:build tools

// Package tools pins modules that later M1 tasks import (plan task 24, approval point D1).
// The build tag keeps this file out of every build; go mod tidy still reads it, so the
// pins stay in go.mod and go.sum. Remove a line once real code imports that module.
package tools

import (
	// Switch, frame handling and DHCP for av-netstack, plan task 27 (ruling Q1 (b)).
	_ "github.com/containers/gvisor-tap-vsock/pkg/virtualnetwork"
	// Userspace TCP/IP stack, pinned commit of the go branch (spec 15.2).
	_ "gvisor.dev/gvisor/pkg/tcpip/stack"
)
