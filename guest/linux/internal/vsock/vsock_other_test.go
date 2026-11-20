//go:build !linux

package vsock

import (
	"testing"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// Off Linux the kernel has no vsock for the guest: KernelBind fails, so a
// macOS build of the guest can never serve a channel.
func TestKernelBindFailsOffLinux(t *testing.T) {
	l, err := KernelBind(proto.PortControl)
	if err == nil {
		_ = l.Close()
		t.Fatal("KernelBind worked off Linux")
	}
}
