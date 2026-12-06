// Package dnsgate is the DNS of av-netstack (spec 10.3, amendment B4, plan
// rulings G3 and G4).
//
// Every A query for a valid name gets a synthetic address from a private
// pool, in modes allowlist and open, also for a name that is always blocked: the
// refusal happens later, in av-proxy. AAAA gets an empty answer, since the VM
// has no IPv6. Every other query type gets an empty answer too, and the
// caller records it. No query ever leaves the host: this package has no
// resolver and no network access at all.
//
// The name table maps each synthetic address back to its name for the whole
// run. It is bounded; when it is full an A query for a new name gets
// SERVFAIL, which the caller counts and records (review B1-3), and an address
// is never given to a second name.
//
// In mode blocked (amendment C65) only the names of the agent's own rules
// are answered; every other name gets NXDOMAIN (Gate.Restrict).
//
// NXDOMAIN is kept for a name that is not a valid host name (ruling G4,
// review B1-4): an underscore, an address written as a name, a numeric last
// label, a wildcard, and localhost with every name under it, which RFC 6761
// section 6.3 tells a DNS server to answer negatively.
package dnsgate

import (
	"encoding/binary"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/miekg/dns"
	"gitlab.com/koushamad/aviary/gateway/internal/policy"
)

// PoolPrefix is the pool of synthetic addresses (spec 10.3).
const PoolPrefix = "198.18.0.0/15"

// TTL is the time to live of every answer, in seconds (spec 10.3).
const TTL = 60

// Limits per VM. Spec is silent on all of them: starting values in the
// manner of ADR 0007 (plan ruling G17).
const (
	// MaxNames is the size of the name table. The pool holds 131072
	// addresses; a run that touches more than 8192 names is not a normal run.
	MaxNames = 8192
	// MaxQueriesPerSecond is the steady rate of DNS queries a VM may send.
	MaxQueriesPerSecond = 100
	// QueryBurst is how many queries a VM may send at once above the rate.
	QueryBurst = 200
	// MaxQueryBytes is the longest query accepted, over UDP or TCP. A real
	// query for one name is far shorter; 1232 is the usual EDNS buffer size.
	MaxQueryBytes = 1232
	// replyUDPBytes is the largest UDP reply when the query offers EDNS.
	replyUDPBytes = 1232
)

// Drop kinds this package reports. They are drop counter kinds of the wire.
// DropTableFull counts the queries answered SERVFAIL because the name table
// is full; the others count queries that got no reply.
const (
	DropRateLimit = "dns-rate-limit"
	DropMalformed = "dns-malformed"
	DropTableFull = "name-table-full"
)

// Reasons for the record of a query.
const (
	ReasonNameRefused     = "name refused by the host rules"
	ReasonOpcode          = "DNS opcode not supported"
	ReasonFormat          = "DNS query with other than one question of class IN"
	ReasonNoIPv6          = "AAAA answered empty: the VM has no IPv6"
	ReasonTableFull       = "name table full: SERVFAIL for a new name"
	ReasonBlockedMode     = "name refused: the network mode is blocked"
	reasonTypeEmptyPrefix = "query type "
	reasonTypeEmptySuffix = " answered empty: not resolved in this version"
)

var pool = netip.MustParsePrefix(PoolPrefix)

// InPool reports whether a is inside the synthetic pool.
func InPool(a netip.Addr) bool { return pool.Contains(a.Unmap()) }

// Table maps names to synthetic addresses and back, for one run.
type Table struct {
	mu     sync.Mutex
	max    int
	byName map[string]netip.Addr
	byAddr map[netip.Addr]string
	next   uint32
}

// NewTable returns an empty table that holds at most max names. A max of
// zero, below zero or above MaxNames means MaxNames.
func NewTable(max int) *Table {
	if max <= 0 || max > MaxNames {
		max = MaxNames
	}
	return &Table{max: max, byName: map[string]netip.Addr{}, byAddr: map[netip.Addr]string{}}
}

// Assign returns the address of name, giving it the next free address when
// it has none. It returns false when the table is full. name must already be
// canonical.
func (t *Table) Assign(name string) (netip.Addr, bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if a, ok := t.byName[name]; ok {
		return a, true
	}
	if len(t.byName) >= t.max {
		return netip.Addr{}, false
	}
	base := pool.Addr().As4()
	start := binary.BigEndian.Uint32(base[:])
	for {
		t.next++
		var b [4]byte
		binary.BigEndian.PutUint32(b[:], start+t.next)
		// Spec is silent: addresses ending in .0 or .255 are skipped, so no
		// guest tool takes a synthetic address for a network or broadcast
		// address.
		if b[3] == 0 || b[3] == 255 {
			continue
		}
		a := netip.AddrFrom4(b)
		if !pool.Contains(a) {
			// Unreachable while MaxNames is far below the pool size.
			return netip.Addr{}, false
		}
		t.byName[name] = a
		t.byAddr[a] = name
		return a, true
	}
}

// Name returns the name a synthetic address was given to.
func (t *Table) Name(a netip.Addr) (string, bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	n, ok := t.byAddr[a.Unmap()]
	return n, ok
}

// Len returns the number of names in the table.
func (t *Table) Len() int {
	t.mu.Lock()
	defer t.mu.Unlock()
	return len(t.byName)
}

// Limiter is a token bucket for queries. It is safe for concurrent use.
type Limiter struct {
	mu     sync.Mutex
	rate   float64
	burst  float64
	tokens float64
	last   time.Time
	now    func() time.Time
}

// NewLimiter returns a full bucket with rate tokens a second, at most burst.
// A nil now means time.Now.
func NewLimiter(rate, burst int, now func() time.Time) *Limiter {
	if now == nil {
		now = time.Now
	}
	return &Limiter{rate: float64(rate), burst: float64(burst), tokens: float64(burst), last: now(), now: now}
}

// Allow takes one token, or returns false when none is left.
func (l *Limiter) Allow() bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now()
	if el := now.Sub(l.last).Seconds(); el > 0 {
		l.tokens += el * l.rate
		if l.tokens > l.burst {
			l.tokens = l.burst
		}
	}
	l.last = now
	if l.tokens < 1 {
		return false
	}
	l.tokens--
	return true
}

// Gate answers the queries of one VM.
type Gate struct {
	Table   *Table
	Limiter *Limiter
	// only, when set, is the policy whose names alone are answered (mode
	// blocked, amendment C65). Nil answers every valid name.
	only atomic.Pointer[policy.Policy]
}

// Restrict makes the gate answer only the names p names (policy.HostNamed),
// with NXDOMAIN for every other name. Nil lifts the restriction. A policy
// whose mode is not valid answers no name, so a bad restriction fails closed.
// It is safe to call while queries are answered.
func (g *Gate) Restrict(p *policy.Policy) {
	if p == nil {
		g.only.Store(nil)
		return
	}
	c := *p
	g.only.Store(&c)
}

// New returns a gate with the limits of this package.
func New(now func() time.Time) *Gate {
	return &Gate{Table: NewTable(MaxNames), Limiter: NewLimiter(MaxQueriesPerSecond, QueryBurst, now)}
}

// Transport is how a query arrived.
type Transport int

const (
	// UDP is a query in one datagram.
	UDP Transport = iota + 1
	// TCP is a query on a stream, without its two-byte length.
	TCP
)

// Outcome is what to do with one query.
type Outcome struct {
	// Reply is the packed answer. Nil means send nothing.
	Reply []byte
	// Drop is the drop kind when the query was dropped, with Reply nil.
	Drop string
	// Name is the canonical name asked for, empty when it was refused.
	Name string
	// Qtype is the query type, 0 when the query had no single question.
	Qtype uint16
	// Addr is the synthetic address answered, for an A query.
	Addr netip.Addr
	// Refused is true when the query was answered with an error code.
	Refused bool
	// TableFull is true when an A query for a new name was answered with
	// SERVFAIL because the name table is full. The caller counts it under
	// DropTableFull and records it.
	TableFull bool
	// Reason says why the answer is empty or refused, for the record.
	Reason string
}

// Answer handles one query. It never panics on any input.
func (g *Gate) Answer(query []byte, tr Transport) Outcome {
	if !g.Limiter.Allow() {
		return Outcome{Drop: DropRateLimit}
	}
	if len(query) == 0 || len(query) > MaxQueryBytes {
		return Outcome{Drop: DropMalformed}
	}
	q := new(dns.Msg)
	if err := q.Unpack(query); err != nil || q.Response {
		return Outcome{Drop: DropMalformed}
	}
	resp := new(dns.Msg)
	resp.SetReply(q)
	resp.RecursionAvailable = true
	size := dns.MinMsgSize
	if opt := q.IsEdns0(); opt != nil {
		size = min(max(int(opt.UDPSize()), dns.MinMsgSize), replyUDPBytes)
		resp.SetEdns0(replyUDPBytes, false)
	}
	var out Outcome
	switch {
	case q.Opcode != dns.OpcodeQuery:
		resp.Rcode = dns.RcodeNotImplemented
		out.Refused, out.Reason = true, ReasonOpcode
	case len(q.Question) != 1 || q.Question[0].Qclass != dns.ClassINET:
		resp.Rcode = dns.RcodeFormatError
		out.Refused, out.Reason = true, ReasonFormat
	default:
		question := q.Question[0]
		out.Qtype = question.Qtype
		name, ok := CanonicalName(question.Name)
		if !ok {
			resp.Rcode = dns.RcodeNameError
			out.Refused, out.Reason = true, ReasonNameRefused
			break
		}
		if only := g.only.Load(); only != nil && !policy.HostNamed(*only, name) {
			resp.Rcode = dns.RcodeNameError
			out.Refused, out.Reason = true, ReasonBlockedMode
			break
		}
		out.Name = name
		switch question.Qtype {
		case dns.TypeA:
			addr, ok := g.Table.Assign(name)
			if !ok {
				// Spec is silent: SERVFAIL, so the guest's resolver fails
				// at once instead of waiting, and is not told that the
				// name does not exist (review B1-3).
				resp.Rcode = dns.RcodeServerFailure
				out.Refused, out.TableFull, out.Reason = true, true, ReasonTableFull
				break
			}
			out.Addr = addr
			resp.Answer = append(resp.Answer, &dns.A{
				Hdr: dns.RR_Header{Name: question.Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: TTL},
				A:   net.IP(addr.AsSlice()),
			})
		case dns.TypeAAAA:
			out.Reason = ReasonNoIPv6
		default:
			out.Reason = reasonTypeEmptyPrefix + typeName(question.Qtype) + reasonTypeEmptySuffix
		}
	}
	if tr == UDP {
		resp.Truncate(size)
	}
	b, err := resp.Pack()
	if err != nil {
		return Outcome{Drop: DropMalformed}
	}
	out.Reply = b
	return out
}

// typeName is the mnemonic of a query type, or TYPE and its number.
func typeName(t uint16) string {
	if s, ok := dns.TypeToString[t]; ok {
		return s
	}
	return "TYPE" + strconv.Itoa(int(t))
}

// CanonicalName returns the canonical form of a query name: lower case,
// without the trailing dot. It refuses every name the policy's host rules
// refuse (CanonicalHost, review A-8), an address written as a name, and
// localhost and every name under it, which a record may not carry.
func CanonicalName(qname string) (string, bool) {
	if len(qname) < 2 || !strings.HasSuffix(qname, ".") || strings.HasSuffix(qname, "..") {
		return "", false
	}
	// The policy rejects a backslash, so an escaped byte in a label never
	// passes.
	h, addr, err := policy.CanonicalHost(qname)
	if err != nil || addr.IsValid() || strings.Contains(h, "*") {
		return "", false
	}
	if h == "localhost" || strings.HasSuffix(h, ".localhost") {
		return "", false
	}
	return h, true
}
