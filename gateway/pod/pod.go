// Package pod is what the keeper of a run on a cluster needs of the gateway: its ends of the named sockets
// to the three helpers, and the messages on them.
//
// It adds nothing to the internal packages it names. It is here because the keeper is a module of its
// own, and because a second copy of the checks on the sockets and the messages could differ from the
// first.
package pod

import (
	"context"
	"errors"
	"io"
	"net"

	"github.com/iRavenIO/aviary/gateway/internal/pairsock"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Users are the users of the four containers of a keeper pod. Each is its own and none is root.
type Users struct {
	Keeper, Netstack, Proxy, Injector uint32
}

// Conn holds the keeper's connections to one helper.
type Conn struct {
	Control net.Conn // messages to the helper
	Records net.Conn // records from it
	// Frames has one Ethernet frame per message. Only av-netstack has it.
	Frames net.Conn
}

// Conns holds the keeper's connections to the helpers.
type Conns struct {
	Netstack, Proxy, Injector Conn
}

// Close closes every connection.
func (c *Conns) Close() {
	for _, h := range []Conn{c.Netstack, c.Proxy, c.Injector} {
		for _, n := range []net.Conn{h.Control, h.Records, h.Frames} {
			if n != nil {
				_ = n.Close()
			}
		}
	}
}

// Open opens the keeper's sockets below base and waits for the three helpers until ctx ends. The kernel
// has named the user at the other end of each connection that it returns.
func Open(ctx context.Context, base string, u Users) (*Conns, error) {
	seen := map[uint32]bool{}
	for _, id := range []uint32{u.Keeper, u.Netstack, u.Proxy, u.Injector} {
		if id == 0 || seen[id] {
			return nil, errors.New("pod: each container has a user of its own, and none is root")
		}
		seen[id] = true
	}
	set, err := pairsock.Open(ctx, pairsock.Config{Base: base, Self: pairsock.Keeper, UIDs: map[pairsock.Party]uint32{
		pairsock.Keeper: u.Keeper, pairsock.Netstack: u.Netstack, pairsock.Proxy: u.Proxy, pairsock.Injector: u.Injector,
	}})
	if err != nil {
		return nil, err
	}
	return &Conns{
		Netstack: Conn{
			Control: set.Take(pairsock.Netstack, pairsock.Control),
			Records: set.Take(pairsock.Netstack, pairsock.Records),
			Frames:  set.Take(pairsock.Netstack, pairsock.Frames),
		},
		Proxy: Conn{
			Control: set.Take(pairsock.Proxy, pairsock.Control),
			Records: set.Take(pairsock.Proxy, pairsock.Records),
		},
		Injector: Conn{
			Control: set.Take(pairsock.Injector, pairsock.Control),
			Records: set.Take(pairsock.Injector, pairsock.Records),
		},
	}, nil
}

// The messages. Their checks are in the internal package.
type (
	Message         = wire.Message
	Rule            = wire.Rule
	Policy          = wire.Policy
	Start           = wire.Start
	InjectorConfig  = wire.InjectorConfig
	GivenCredential = wire.GivenCredential
	Exception       = wire.Exception
	BlockRange      = wire.BlockRange
	BlockRanges     = wire.BlockRanges
	SetMode         = wire.SetMode
	AllowRule       = wire.AllowRule
	RemoveRule      = wire.RemoveRule
	SetRules        = wire.SetRules
	Stop            = wire.Stop

	Connection        = wire.Connection
	Exchange          = wire.Exchange
	DropCounters      = wire.DropCounters
	CloneLoginGone    = wire.CloneLoginGone
	RulesSet          = wire.RulesSet
	MakeSealingKey    = wire.MakeSealingKey
	SealedSecret      = wire.SealedSecret
	SealingKey        = wire.SealingKey
	SecretOpened      = wire.SecretOpened
	ModelCallLimit    = wire.ModelCallLimit
	Alert             = wire.Alert
	Event             = wire.Event
	Capture           = wire.Capture
	CACertificate     = wire.CACertificate
	SSHStream         = wire.SSHStream
	SSHSession        = wire.SSHSession
	BrowserCookieSeen = wire.BrowserCookieSeen
)

// Network modes, and the numbers of a BlockRanges.
const (
	MaxSealedForBytes = wire.MaxSealedForBytes

	ModeAllowlist = wire.ModeAllowlist
	// MostModelCalls is the highest limit that a start can name.
	MostModelCalls = wire.MostModelCalls
	ModeOpen       = wire.ModeOpen
	ModeBlocked    = wire.ModeBlocked

	BlockReasonAddress     = wire.BlockReasonAddress
	BlockReasonCountry     = wire.BlockReasonCountry
	MaxBlockRanges         = wire.MaxBlockRanges
	MaxBlockRangesPerFrame = wire.MaxBlockRangesPerFrame
	MaxExceptions          = wire.MaxExceptions
)

// Send checks m and writes it as one frame.
func Send(w io.Writer, m Message) error { return wire.WriteMessage(wire.NewWriter(w), m) }

// Records reads the records of one helper. It is not safe for concurrent use.
type Records struct{ r *wire.Reader }

// NewRecords returns a reader of the records on r.
func NewRecords(r io.Reader) *Records { return &Records{wire.NewReader(r)} }

// Next returns the next record. io.EOF says that the helper ended its records between two of them. A
// helper reads bytes of the program, so every record is checked as if a stranger had sent it.
func (r *Records) Next() (Message, error) { return wire.ReadMessage(r.r, wire.RecordChannel) }
