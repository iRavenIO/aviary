package vsock

import (
	"errors"
	"net"
	"testing"

	mdvsock "github.com/mdlayher/vsock"

	"gitlab.com/koushamad/aviary/guest/linux/internal/agent/agenttest"
	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

func TestIsHostAcceptsTheHostCIDOnly(t *testing.T) {
	cases := []struct {
		cid  uint32
		want bool
	}{
		{0, false},          // the hypervisor
		{1, false},          // the guest's local loopback
		{2, true},           // the host
		{3, false},          // the guest's own CID under Virtualization.framework
		{4, false},          // another VM
		{1000, false},       // another VM
		{0xFFFFFFFE, false}, // just below VMADDR_CID_ANY
		{0xFFFFFFFF, false}, // VMADDR_CID_ANY
	}
	for _, c := range cases {
		for _, port := range []uint32{0, 1019, 1020, 1024, 50000, 0xFFFFFFFF} {
			addr := &mdvsock.Addr{ContextID: c.cid, Port: port}
			if got := IsHost(addr); got != c.want {
				t.Errorf("IsHost(%v) = %v, want %v", addr, got, c.want)
			}
		}
	}
}

func TestIsHostRefusesOtherAddresses(t *testing.T) {
	var nilAddr *mdvsock.Addr
	cases := []net.Addr{
		nil,
		nilAddr,
		agenttest.Addr{CID: HostCID, Port: 1020},
		&net.TCPAddr{IP: net.IPv4(2, 0, 0, 0), Port: 1020},
		&net.UnixAddr{Name: "2", Net: "unix"},
	}
	for _, addr := range cases {
		if IsHost(addr) {
			t.Errorf("IsHost(%#v) = true", addr)
		}
	}
}

func TestHostCIDIsTwo(t *testing.T) {
	if HostCID != 2 {
		t.Fatalf("HostCID = %d", HostCID)
	}
}

func TestChannelPortsAreTheSevenPrivilegedPorts(t *testing.T) {
	want := []uint32{1020, 1021, 1022, 1023, 1019, 1018, 1017}
	got := ChannelPorts()
	if len(got) != len(want) {
		t.Fatalf("ports %v", got)
	}
	for i, p := range got {
		if p != want[i] {
			t.Fatalf("ports %v, want %v", got, want)
		}
		if p >= proto.FirstUnprivilegedPort {
			t.Fatalf("port %d is not below %d", p, proto.FirstUnprivilegedPort)
		}
	}
	got[0] = 1024
	if ChannelPorts()[0] != 1020 {
		t.Fatal("a caller changed the port table")
	}
}

func TestListenerOpensTheChannelPorts(t *testing.T) {
	var bound []uint32
	listen := Listener(func(port uint32) (net.Listener, error) {
		bound = append(bound, port)
		return agenttest.NewListener(port), nil
	})
	for _, port := range ChannelPorts() {
		l, err := listen(port)
		if err != nil {
			t.Fatalf("port %d: %v", port, err)
		}
		if l == nil {
			t.Fatalf("port %d: no listener", port)
		}
		_ = l.Close()
	}
	if len(bound) != 7 {
		t.Fatalf("bound %v", bound)
	}
}

func TestListenerRefusesOtherPorts(t *testing.T) {
	called := false
	listen := Listener(func(port uint32) (net.Listener, error) {
		called = true
		return agenttest.NewListener(port), nil
	})
	for _, port := range []uint32{0, 22, 1016, 1024, 1025, 1026, 1027, 50000, 0xFFFFFFFF} {
		if l, err := listen(port); err == nil {
			_ = l.Close()
			t.Errorf("port %d was opened", port)
		}
	}
	// Security (A1): no unprivileged port opens, whatever its number; an
	// unprivileged guest process could bind it first.
	for port := uint32(proto.FirstUnprivilegedPort); port < 70_000; port++ {
		if l, err := listen(port); err == nil {
			_ = l.Close()
			t.Fatalf("unprivileged port %d was opened", port)
		}
	}
	if called {
		t.Fatal("bind was called for a port that is not a channel port")
	}
}

func TestListenerPassesTheBindError(t *testing.T) {
	want := errors.New("permission denied")
	listen := Listener(func(uint32) (net.Listener, error) { return nil, want })
	if _, err := listen(proto.PortControl); !errors.Is(err, want) {
		t.Fatalf("err %v", err)
	}
}
