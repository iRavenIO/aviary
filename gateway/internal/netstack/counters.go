package netstack

import (
	"sync"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Drop kinds (spec 10.2: every drop is counted per run). Spec is silent on
// the list; each is a drop counter kind of the wire.
const (
	// Frames.
	KindShortFrame    = "short-frame"
	KindLongFrame     = "long-frame"
	KindForeignFrame  = "foreign-frame"
	KindSpoofedSource = "spoofed-source"
	KindMalformed     = "malformed-packet"
	KindFragment      = "ip-fragment"
	KindIPv6          = "ipv6"
	KindEthertype     = "other-ethertype"
	KindICMP          = "icmp"
	KindIPProtocol    = "ip-protocol"
	KindMulticast     = "multicast"
	KindBroadcast     = "broadcast"
	KindMartian       = "martian-destination"
	// Transport.
	KindUDP              = "udp"
	KindQUIC             = "quic"
	KindTCP              = "tcp"
	KindConnectionLimit  = "tcp-connection-limit"
	KindPendingLimit     = "tcp-pending-limit"
	KindDNSFlowLimit     = "dns-flow-limit"
	KindDNSReplyFailed   = "dns-reply-failed"
	KindProxyUnavailable = "proxy-unavailable"
	// Records.
	KindRecordOverflow = "record-overflow"
	KindRecordInvalid  = "record-invalid"
	// KindRecordRateLimit counts the blocked records not written over the
	// blocked-record bucket (review B1-5).
	KindRecordRateLimit = "record-rate-limit"
)

// Counters holds the drop counters of one run. It is safe for concurrent
// use.
type Counters struct {
	mu      sync.Mutex
	now     func() time.Time
	byKind  map[string]*wire.DropCounter
	order   []string
	changed bool
}

// NewCounters returns empty counters. A nil now means time.Now.
func NewCounters(now func() time.Time) *Counters {
	if now == nil {
		now = time.Now
	}
	return &Counters{now: now, byKind: map[string]*wire.DropCounter{}}
}

// Add counts one drop of kind.
func (c *Counters) Add(kind string) { c.AddN(kind, 1) }

// AddN counts n drops of kind.
func (c *Counters) AddN(kind string, n uint64) {
	if n == 0 {
		return
	}
	ts := c.now().UnixMicro()
	c.mu.Lock()
	defer c.mu.Unlock()
	d, ok := c.byKind[kind]
	if !ok {
		if len(c.order) >= wire.MaxDropCounters {
			return
		}
		d = &wire.DropCounter{Kind: kind, FirstTs: ts}
		c.byKind[kind] = d
		c.order = append(c.order, kind)
	}
	d.Packets += n
	if ts > d.LastTs {
		d.LastTs = ts
	}
	c.changed = true
}

// Get returns the count of kind.
func (c *Counters) Get(kind string) uint64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	if d, ok := c.byKind[kind]; ok {
		return d.Packets
	}
	return 0
}

// Snapshot returns the totals and whether anything changed since the last
// snapshot.
func (c *Counters) Snapshot() (wire.DropCounters, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := wire.DropCounters{Counters: make([]wire.DropCounter, 0, len(c.order))}
	for _, k := range c.order {
		out.Counters = append(out.Counters, *c.byKind[k])
	}
	changed := c.changed
	c.changed = false
	return out, changed
}
