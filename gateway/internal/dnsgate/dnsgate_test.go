package dnsgate

import (
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/miekg/dns"
)

func query(t testing.TB, name string, qtype uint16) []byte {
	t.Helper()
	q := new(dns.Msg)
	q.SetQuestion(name, qtype)
	b, err := q.Pack()
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func unpack(t *testing.T, b []byte) *dns.Msg {
	t.Helper()
	m := new(dns.Msg)
	if err := m.Unpack(b); err != nil {
		t.Fatalf("reply does not unpack: %v", err)
	}
	return m
}

// unlimited is a gate whose rate limit never bites.
func unlimited() *Gate {
	return &Gate{Table: NewTable(MaxNames), Limiter: NewLimiter(1e9, 1e9, nil)}
}

func TestAQueriesGetStableSyntheticAddresses(t *testing.T) {
	g := unlimited()
	first := g.Answer(query(t, "Example.COM.", dns.TypeA), UDP)
	if first.Drop != "" || first.Refused {
		t.Fatalf("A query dropped or refused: %+v", first)
	}
	m := unpack(t, first.Reply)
	if len(m.Answer) != 1 {
		t.Fatalf("answers %d, want 1", len(m.Answer))
	}
	a := m.Answer[0].(*dns.A)
	addr, _ := netip.AddrFromSlice(a.A.To4())
	if !InPool(addr) || addr != first.Addr {
		t.Fatalf("address %s is not the synthetic one %s from the pool", addr, first.Addr)
	}
	if a.Hdr.Ttl != TTL {
		t.Errorf("TTL %d, want %d", a.Hdr.Ttl, TTL)
	}
	if first.Name != "example.com" {
		t.Errorf("name %q, want example.com", first.Name)
	}
	again := g.Answer(query(t, "example.com.", dns.TypeA), TCP)
	if again.Addr != first.Addr {
		t.Errorf("same name got %s then %s", first.Addr, again.Addr)
	}
	other := g.Answer(query(t, "other.example.", dns.TypeA), UDP)
	if other.Addr == first.Addr {
		t.Error("two names share one address")
	}
	if n, ok := g.Table.Name(first.Addr); !ok || n != "example.com" {
		t.Errorf("table maps %s to %q", first.Addr, n)
	}
	if _, ok := g.Table.Name(netip.MustParseAddr("198.18.200.1")); ok {
		t.Error("an address never handed out has a name")
	}
}

// TestAlwaysBlockedNamesStillResolve: ruling G4, the refusal is av-proxy's.
func TestAlwaysBlockedNamesStillResolve(t *testing.T) {
	g := unlimited()
	o := g.Answer(query(t, "evil.example.", dns.TypeA), UDP)
	if !o.Addr.IsValid() || o.Refused {
		t.Fatalf("a name got no synthetic address: %+v", o)
	}
}

func TestOtherTypesGetAnEmptyAnswerAndAReason(t *testing.T) {
	g := unlimited()
	for _, qt := range []uint16{dns.TypeAAAA, dns.TypeTXT, dns.TypeMX, dns.TypeSRV, dns.TypeHTTPS, dns.TypeSVCB, dns.TypeANY, 65000} {
		o := g.Answer(query(t, "example.com.", qt), UDP)
		if o.Drop != "" || o.Refused || o.Addr.IsValid() {
			t.Errorf("type %d: %+v", qt, o)
			continue
		}
		m := unpack(t, o.Reply)
		if len(m.Answer) != 0 || m.Rcode != dns.RcodeSuccess {
			t.Errorf("type %d: %d answers, rcode %d; want an empty answer", qt, len(m.Answer), m.Rcode)
		}
		if o.Reason == "" {
			t.Errorf("type %d: no reason for the record", qt)
		}
	}
	if g.Table.Len() != 0 {
		t.Error("a query that is not A took a table entry")
	}
}

func TestRefusedNamesGetNXDOMAINAndNoAddress(t *testing.T) {
	g := unlimited()
	for _, name := range []string{
		"localhost.", "a.localhost.", "127.0.0.1.", "1.2.3.4.", "example.0x7f.", "example.123.",
		"under_score.example.", `a\000b.example.`, `a\.b.example.`, `\200.example.`, "*.example.com.",
		"-bad.example.", ".", strings.Repeat("a", 64) + ".example.",
	} {
		q := new(dns.Msg)
		q.SetQuestion(name, dns.TypeA)
		b, err := q.Pack()
		if err != nil {
			continue // miekg refuses to build it; the fuzz target covers raw bytes
		}
		o := g.Answer(b, UDP)
		if o.Drop != "" {
			t.Errorf("%q dropped as %s", name, o.Drop)
			continue
		}
		if !o.Refused || o.Name != "" || o.Addr.IsValid() || o.Reason != ReasonNameRefused {
			t.Errorf("%q: %+v, want refused", name, o)
		}
		if m := unpack(t, o.Reply); m.Rcode != dns.RcodeNameError || len(m.Answer) != 0 {
			t.Errorf("%q: rcode %d with %d answers", name, m.Rcode, len(m.Answer))
		}
	}
	if g.Table.Len() != 0 {
		t.Error("a refused name took a table entry")
	}
}

// TestEveryValidHostNameGetsAnAddress pins ruling G4 as review B1-4 left
// it: NXDOMAIN only for a name that is not a valid host name (the test
// above); every valid one gets a synthetic A answer. The gate has no network
// mode, so this holds in both modes.
func TestEveryValidHostNameGetsAnAddress(t *testing.T) {
	g := unlimited()
	for _, name := range []string{
		"example.com.", "EXAMPLE.Com.", "intranet.", "a.", "1.example.com.", "x-y.example.",
		"xn--bcher-kva.example.", "localhost.example.com.", "metadata.google.internal.",
		strings.Repeat("a", 63) + ".example.",
		strings.Repeat(strings.Repeat("b", 62)+".", 3) + strings.Repeat("c", 62) + ".",
	} {
		o := g.Answer(query(t, name, dns.TypeA), UDP)
		if o.Drop != "" || o.Refused || !InPool(o.Addr) {
			t.Errorf("%q: %+v, want a synthetic address", name, o)
			continue
		}
		if m := unpack(t, o.Reply); m.Rcode != dns.RcodeSuccess || len(m.Answer) != 1 {
			t.Errorf("%q: rcode %d with %d answers", name, m.Rcode, len(m.Answer))
		}
	}
}

func TestMalformedQueriesAreDropped(t *testing.T) {
	g := unlimited()
	resp := new(dns.Msg)
	resp.SetQuestion("example.com.", dns.TypeA)
	resp.Response = true
	rb, _ := resp.Pack()
	valid := query(t, "example.com.", dns.TypeA)
	for name, b := range map[string][]byte{
		"empty":     nil,
		"garbage":   []byte("not a dns message at all"),
		"truncated": valid[:len(valid)-3],
		"response":  rb,
		"oversized": append(append([]byte{}, valid...), make([]byte, MaxQueryBytes)...),
	} {
		if o := g.Answer(b, UDP); o.Drop != DropMalformed || o.Reply != nil {
			t.Errorf("%s: %+v, want dropped as malformed", name, o)
		}
	}
}

func TestOpcodeAndQuestionCountAreRefused(t *testing.T) {
	g := unlimited()
	q := new(dns.Msg)
	q.SetQuestion("example.com.", dns.TypeA)
	q.Opcode = dns.OpcodeUpdate
	b, _ := q.Pack()
	if o := g.Answer(b, UDP); !o.Refused || unpack(t, o.Reply).Rcode != dns.RcodeNotImplemented {
		t.Errorf("update: %+v", o)
	}
	two := new(dns.Msg)
	two.SetQuestion("a.example.", dns.TypeA)
	two.Question = append(two.Question, dns.Question{Name: "b.example.", Qtype: dns.TypeA, Qclass: dns.ClassINET})
	b, _ = two.Pack()
	if o := g.Answer(b, UDP); !o.Refused || unpack(t, o.Reply).Rcode != dns.RcodeFormatError || o.Addr.IsValid() {
		t.Errorf("two questions: %+v", o)
	}
	chaos := new(dns.Msg)
	chaos.SetQuestion("version.bind.", dns.TypeTXT)
	chaos.Question[0].Qclass = dns.ClassCHAOS
	b, _ = chaos.Pack()
	if o := g.Answer(b, UDP); !o.Refused || unpack(t, o.Reply).Rcode != dns.RcodeFormatError {
		t.Errorf("class CHAOS: %+v", o)
	}
}

// TestFullTableFailsNewNamesButKeepsOldOnes: review B1-3. A new name gets
// SERVFAIL, with its name and reason for the record, never silence.
func TestFullTableFailsNewNamesButKeepsOldOnes(t *testing.T) {
	g := &Gate{Table: NewTable(2), Limiter: NewLimiter(1e9, 1e9, nil)}
	a := g.Answer(query(t, "a.example.", dns.TypeA), UDP)
	g.Answer(query(t, "b.example.", dns.TypeA), UDP)
	c := g.Answer(query(t, "c.example.", dns.TypeA), UDP)
	if c.Drop != "" || c.Reply == nil || !c.TableFull || !c.Refused || c.Name != "c.example" ||
		c.Reason != ReasonTableFull || c.Addr.IsValid() {
		t.Fatalf("third name: %+v, want SERVFAIL as table full", c)
	}
	if m := unpack(t, c.Reply); m.Rcode != dns.RcodeServerFailure || len(m.Answer) != 0 {
		t.Fatalf("third name: rcode %d with %d answers", m.Rcode, len(m.Answer))
	}
	if again := g.Answer(query(t, "a.example.", dns.TypeA), UDP); again.Addr != a.Addr {
		t.Errorf("a known name lost its address when the table was full")
	}
	if g.Table.Len() != 2 {
		t.Errorf("table holds %d names, want 2", g.Table.Len())
	}
}

func TestNewTableClampsItsSize(t *testing.T) {
	for _, n := range []int{-1, 0, MaxNames + 1} {
		if got := NewTable(n).max; got != MaxNames {
			t.Errorf("NewTable(%d) holds %d, want %d", n, got, MaxNames)
		}
	}
}

func TestTableNeverHandsOutNetworkOrBroadcastAddresses(t *testing.T) {
	tb := NewTable(MaxNames)
	seen := map[netip.Addr]bool{}
	for i := 0; i < 600; i++ {
		a, ok := tb.Assign("n" + strconv.Itoa(i) + ".example")
		if !ok {
			t.Fatal("table full too early")
		}
		b := a.As4()
		if b[3] == 0 || b[3] == 255 || seen[a] || !InPool(a) {
			t.Fatalf("bad address %s", a)
		}
		seen[a] = true
	}
}

func TestRateLimitDropsAndRefills(t *testing.T) {
	var mu sync.Mutex
	now := time.Unix(1000, 0)
	clock := func() time.Time {
		mu.Lock()
		defer mu.Unlock()
		return now
	}
	g := &Gate{Table: NewTable(10), Limiter: NewLimiter(2, 3, clock)}
	q := query(t, "example.com.", dns.TypeA)
	for i := 0; i < 3; i++ {
		if o := g.Answer(q, UDP); o.Drop != "" {
			t.Fatalf("query %d inside the burst dropped", i)
		}
	}
	if o := g.Answer(q, UDP); o.Drop != DropRateLimit || o.Reply != nil {
		t.Fatalf("query over the burst: %+v", o)
	}
	mu.Lock()
	now = now.Add(time.Second)
	mu.Unlock()
	for i := 0; i < 2; i++ {
		if o := g.Answer(q, UDP); o.Drop != "" {
			t.Fatalf("query %d after a refill dropped", i)
		}
	}
	if o := g.Answer(q, UDP); o.Drop != DropRateLimit {
		t.Fatal("the refill gave more than the rate")
	}
}

func TestUDPRepliesRespectTheSize(t *testing.T) {
	g := unlimited()
	q := new(dns.Msg)
	q.SetQuestion("example.com.", dns.TypeA)
	q.SetEdns0(4096, false)
	b, _ := q.Pack()
	o := g.Answer(b, UDP)
	if len(o.Reply) > replyUDPBytes {
		t.Fatalf("reply of %d bytes", len(o.Reply))
	}
	if opt := unpack(t, o.Reply).IsEdns0(); opt == nil || opt.UDPSize() != replyUDPBytes {
		t.Error("EDNS reply does not offer the gate's size")
	}
}

func TestConcurrentAnswers(t *testing.T) {
	g := unlimited()
	var wg sync.WaitGroup
	addrs := make([]netip.Addr, 16)
	for i := range addrs {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			addrs[i] = g.Answer(query(t, "same.example.", dns.TypeA), UDP).Addr
		}(i)
	}
	wg.Wait()
	for _, a := range addrs {
		if a != addrs[0] {
			t.Fatal("concurrent queries for one name got different addresses")
		}
	}
}

// FuzzAnswer feeds raw bytes to the parser. It must never panic, and every
// reply must parse, carry the query's id and answer only pool addresses.
func FuzzAnswer(f *testing.F) {
	f.Add(query(f, "example.com.", dns.TypeA))
	f.Add(query(f, "example.com.", dns.TypeAAAA))
	f.Add(query(f, "localhost.", dns.TypeA))
	f.Add([]byte{0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xc0, 0x0c, 0, 1, 0, 1})
	f.Add([]byte{})
	f.Fuzz(func(t *testing.T, b []byte) {
		g := &Gate{Table: NewTable(4), Limiter: NewLimiter(1e9, 1e9, nil)}
		for _, tr := range []Transport{UDP, TCP} {
			o := g.Answer(b, tr)
			if o.Reply == nil {
				if o.Drop == "" {
					t.Fatal("no reply and no drop kind")
				}
				continue
			}
			m := new(dns.Msg)
			if err := m.Unpack(o.Reply); err != nil {
				t.Fatalf("reply does not parse: %v", err)
			}
			if len(b) >= 2 && m.Id != uint16(b[0])<<8|uint16(b[1]) {
				t.Fatal("reply id differs from the query id")
			}
			for _, rr := range m.Answer {
				a, ok := rr.(*dns.A)
				if !ok {
					t.Fatalf("answer of type %T", rr)
				}
				addr, _ := netip.AddrFromSlice(a.A.To4())
				if !InPool(addr) {
					t.Fatalf("answer %s outside the pool", addr)
				}
			}
			if o.Name != "" {
				if _, ok := CanonicalName(o.Name + "."); !ok {
					t.Fatalf("outcome name %q is not canonical", o.Name)
				}
			}
		}
	})
}
