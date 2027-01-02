package proxy

import (
	"net"

	"github.com/iRavenIO/aviary/gateway/internal/passfd"
)

// The injector channel is a Unix stream socket between av-proxy and
// av-injector. For every request av-proxy hands one end of a new stream over,
// writes the InjectorHeader and the canonical request into the other end, and
// reads the answer from it (internal/passfd).

// Channel errors.
var (
	ErrInjectorChannel   = passfd.ErrChannel
	ErrInjectorMessage   = passfd.ErrMessage
	ErrStreamUnavailable = passfd.ErrUnavailable
)

// Injector opens one stream to av-injector per request.
type Injector interface {
	Open() (net.Conn, error)
}

// InjectorChannel opens streams to av-injector.
type InjectorChannel = passfd.Channel

var (
	// NewInjectorChannel returns an InjectorChannel on a connection.
	NewInjectorChannel = passfd.New
	// ReceiveInjectorStream reads the next stream, for av-injector.
	ReceiveInjectorStream = passfd.Receive
)
