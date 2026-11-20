//go:build linux

package main

import "testing"

// A Linux build wires the kernel's vsock at start-up.
func TestOnLinuxTheTransportIsSet(t *testing.T) {
	if listen == nil || isHost == nil {
		t.Fatal("a Linux build has no vsock transport")
	}
}
