// Package vsock is the guest's vsock transport.
//
// aviary-guest listens on the channel ports, all below 1024, which
// only root can bind in the guest. aviaryd connects in from the host. The
// agent (internal/agent) takes one host connection per port at a time and
// refuses every peer that IsHost does not accept.
package vsock

import (
	"fmt"
	"net"

	mdvsock "github.com/mdlayher/vsock"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// HostCID is the context id of the host.
const HostCID uint32 = mdvsock.Host

// ChannelPorts returns the guest ports a listener may open: control, terminal, events and bulk, then shell,
// forward, ssh and browser.
func ChannelPorts() []uint32 {
	return []uint32{proto.PortControl, proto.PortTerminal, proto.PortEvents, proto.PortBulk, proto.PortShell, proto.PortForward, proto.PortSSH, proto.PortBrowser}
}

// IsHost accepts the address of a vsock peer on the host's CID and nothing
// else. Every other CID is refused: 0 (the hypervisor), 1 (the guest's
// local loopback), the guest's own CID and every other VM. An address of
// another type, or a nil one, is refused too.
func IsHost(addr net.Addr) bool {
	a, ok := addr.(*mdvsock.Addr)
	return ok && a != nil && a.ContextID == HostCID
}

// Bind opens a listener on one guest port.
type Bind func(port uint32) (net.Listener, error)

// KernelBind binds port on the guest's own CID through the kernel.
//
// Nothing else settles the address the guest binds. The guest's own CID is
// the narrowest one that the host reaches: a connection to the local CID 1
// finds no listener, and one to the guest's own CID through the loopback
// arrives with peer CID 1, which IsHost refuses.
func KernelBind(port uint32) (net.Listener, error) {
	return mdvsock.Listen(port, nil)
}

// Listener returns a listen function that opens only the guest channel
// ports, through bind. Any other port is refused before bind is called, so
// a wrong port number can never open a channel that an unprivileged guest
// process could also bind.
func Listener(bind Bind) func(port uint32) (net.Listener, error) {
	return func(port uint32) (net.Listener, error) {
		if !isChannelPort(port) {
			return nil, fmt.Errorf("vsock: port %d is not a guest channel port (%d to %d)",
				port, proto.PortBrowser, proto.PortBulk)
		}
		return bind(port)
	}
}

func isChannelPort(port uint32) bool {
	for _, p := range ChannelPorts() {
		if p == port {
			return true
		}
	}
	return false
}
