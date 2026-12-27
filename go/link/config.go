package link

import (
	"crypto/tls"
	"crypto/x509"
	"errors"
	"time"
)

// Clock is the time as a link sees it. A test can give its own.
type Clock interface {
	Now() time.Time
	// AfterFunc runs f in its own goroutine after d, unless stop is called first.
	AfterFunc(d time.Duration, f func()) (stop func() bool)
}

type systemClock struct{}

func (systemClock) Now() time.Time { return time.Now() }
func (systemClock) AfterFunc(d time.Duration, f func()) func() bool {
	return time.AfterFunc(d, f).Stop
}

// Config is what one end of a link needs. Every field but Identity and Peer may be zero and then has the
// value named beside it.
type Config struct {
	Identity tls.Certificate // the key of this end, made for this run
	Peer     Pin             // the key of the other end

	// Window is how many bytes of one stream this end keeps for a reader that lags, and how many it
	// keeps for a writer. 256 KiB. From 1 KiB to 16 MiB.
	Window int
	// Streams is how many streams of Main the peer may have open at one time. 128. At most 4096.
	Streams int
	// InFlight is how many bytes a lane sends before the peer has confirmed them. It bounds what a frame
	// of class Control waits for. 256 KiB. From 16 KiB to 16 MiB.
	InFlight int

	Handshake time.Duration // for TLS and the first frame of a connection. 10 s
	Silence   time.Duration // how long a peer may send nothing, or leave a frame unconfirmed. 15 s
	Connect   time.Duration // for the first connection. 5 min
	Resume    time.Duration // for a broken connection to come back. 1 min

	Clock Clock // the system's
}

// frameStreams is how many streams of Frames the peer may have open at one time.
const frameStreams = 4

// maxHandshakes is how many connections may be in their handshake at a keeper at one time.
const maxHandshakes = 16

func (c Config) checked() (Config, error) {
	number := func(v *int, def, low, high int) bool {
		if *v == 0 {
			*v = def
		}
		return *v >= low && *v <= high
	}
	span := func(v *time.Duration, def time.Duration) bool {
		if *v == 0 {
			*v = def
		}
		return *v > 0
	}
	ok := number(&c.Window, 256<<10, 1<<10, 16<<20) &&
		number(&c.Streams, 128, 1, 4096) &&
		number(&c.InFlight, 256<<10, 16<<10, 16<<20) &&
		span(&c.Handshake, 10*time.Second) &&
		span(&c.Silence, 15*time.Second) &&
		span(&c.Connect, 5*time.Minute) &&
		span(&c.Resume, time.Minute)
	if !ok {
		return c, errors.New("link: a limit of the configuration is out of range")
	}
	if c.Clock == nil {
		c.Clock = systemClock{}
	}
	if len(c.Identity.Certificate) != 1 || c.Identity.PrivateKey == nil {
		return c, errors.New("link: the identity must be one certificate with its key")
	}
	own, err := x509.ParseCertificate(c.Identity.Certificate[0])
	if err != nil {
		return c, errors.New("link: the certificate of the identity cannot be read")
	}
	if c.Peer == (Pin{}) {
		return c, errors.New("link: the pin of the peer is missing")
	}
	if c.Peer == PinOf(own) {
		return c, errors.New("link: both ends have the same key")
	}
	return c, nil
}
