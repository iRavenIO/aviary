//go:build !linux

package main

import "testing"

// A build for a system other than Linux has no vsock listener, so the guest
// stops at once (see TestWithoutAListenerTheGuestStops).
func TestOffLinuxTheTransportIsUnset(t *testing.T) {
	if listen != nil || isHost != nil {
		t.Fatal("a build off Linux has a vsock transport")
	}
}
