package proxy

import (
	"bufio"
	"bytes"
	"crypto/tls"
	"io"
	"net"
	"sync"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Tests of the bypass list (ruling M7) in av-proxy.

func bypassStart(mode string, bypass []string, deny []string, rules ...wire.Rule) *wire.Start {
	return &wire.Start{Mode: mode, Policy: wire.Policy{Rules: rules, Deny: deny, Bypass: bypass}}
}

// realHello is the client hello crypto/tls writes for sni.
func realHello(t *testing.T, sni string) []byte {
	t.Helper()
	a, b := net.Pipe()
	defer func() { _ = a.Close(); _ = b.Close() }()
	go func() {
		c := tls.Client(b, &tls.Config{ServerName: sni, InsecureSkipVerify: true, NextProtos: []string{"h2"}})
		_ = c.Handshake()
	}()
	_ = a.SetReadDeadline(time.Now().Add(5 * time.Second))
	hdr := make([]byte, 5)
	if _, err := io.ReadFull(a, hdr); err != nil {
		t.Fatal(err)
	}
	body := make([]byte, int(hdr[3])<<8|int(hdr[4]))
	if _, err := io.ReadFull(a, body); err != nil {
		t.Fatal(err)
	}
	return append(hdr, body...)
}

func be16(v int) []byte { return []byte{byte(v >> 8), byte(v)} }

// craftedHello is a client hello with the given extensions, each a type and
// its data.
func craftedHello(exts ...[2][]byte) []byte {
	var b []byte
	b = append(b, 3, 3)
	b = append(b, make([]byte, 32)...)
	b = append(b, 0, 0, 2, 0x13, 1, 1, 0)
	var e []byte
	for _, x := range exts {
		e = append(e, x[0]...)
		e = append(e, be16(len(x[1]))...)
		e = append(e, x[1]...)
	}
	b = append(b, be16(len(e))...)
	b = append(b, e...)
	hs := append([]byte{1, byte(len(b) >> 16), byte(len(b) >> 8), byte(len(b))}, b...)
	return append([]byte{0x16, 3, 1, byte(len(hs) >> 8), byte(len(hs))}, hs...)
}

func sniData(names ...string) []byte {
	var list []byte
	for _, n := range names {
		list = append(list, 0)
		list = append(list, be16(len(n))...)
		list = append(list, n...)
	}
	return append(be16(len(list)), list...)
}

// relayInjector answers every bypass stream with open, keeps what follows
// the header up to want bytes, and answers reply.
type relayInjector struct {
	mu   sync.Mutex
	got  [][]byte
	want int
}

func (r *relayInjector) serve(reply string) func(net.Conn, *bufio.Reader, InjectorHeader) {
	return func(c net.Conn, br *bufio.Reader, _ InjectorHeader) {
		_, _ = c.Write([]byte{BypassOpen})
		buf := make([]byte, r.want)
		_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
		n, _ := io.ReadFull(br, buf)
		r.mu.Lock()
		r.got = append(r.got, buf[:n])
		r.mu.Unlock()
		_, _ = io.WriteString(c, reply)
	}
}

func (r *relayInjector) first() []byte {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.got) == 0 {
		return nil
	}
	return r.got[0]
}

func writeSlowly(c net.Conn, b []byte) {
	go func() {
		for i := range b {
			if _, err := c.Write(b[i : i+1]); err != nil {
				return
			}
		}
	}()
}

func bypassHeads(h *harness) []InjectorHeader {
	var out []InjectorHeader
	for _, s := range h.inj.requests() {
		if s.head.Scheme == SchemeBypass {
			out = append(out, s.head)
		}
	}
	return out
}

// A hello split into one-byte writes reaches av-injector whole and
// unchanged, after the header and the verdict, and the reply comes back.
func TestBypassRelaysTheHelloUnchanged(t *testing.T) {
	hello := realHello(t, "api.example.com")
	ri := &relayInjector{want: len(hello)}
	h := newHarness(t, bypassStart(wire.ModeOpen, []string{"*.example.com"}, nil))
	h.inj.bypass = ri.serve("pong")
	guest, id := h.dial("api.example.com", 443)
	writeSlowly(guest, hello)
	_ = guest.SetReadDeadline(time.Now().Add(10 * time.Second))
	got, err := io.ReadAll(guest)
	if err != nil || string(got) != "pong" {
		t.Fatalf("guest read %q, %v", got, err)
	}
	if !bytes.Equal(ri.first(), hello) {
		t.Fatalf("the injector got %d bytes, not the hello of %d", len(ri.first()), len(hello))
	}
	heads := bypassHeads(h)
	if len(heads) != 1 {
		t.Fatalf("bypass streams %d", len(heads))
	}
	want := InjectorHeader{RunID: testRunID, Scheme: SchemeBypass, Host: "api.example.com", Port: 443}
	if heads[0] != want {
		t.Fatalf("header %+v", heads[0])
	}
	// av-injector's record is the one record of the connection (review 3,
	// A-L2): av-proxy writes no connection, exchange, capture or event.
	h.stop()
	for _, m := range h.recordList() {
		switch m.(type) {
		case wire.Connection, wire.Exchange, wire.Capture, wire.Event:
			t.Fatalf("a bypassed stream %d wrote %T", id, m)
		}
	}
}

// hostWide is a rule with no limit, the only kind that may name a host of
// the bypass list (review 3, A-M1).
func hostWide(id, host string) wire.Rule {
	return wire.Rule{ID: id, Protocol: "http", Host: host, MaxRequestBytes: wire.DefaultMaxRequestBytes}
}

// noConnectionRecord stops the server, so every record is written, and
// fails if stream id has a connection record.
func (h *harness) noConnectionRecord(id uint64) {
	h.t.Helper()
	h.stop()
	for _, c := range h.connections() {
		if c.ID == id {
			h.t.Fatalf("av-proxy wrote a record for stream %d: %+v", id, c)
		}
	}
}

// Every hello the sniffer refuses is refused before av-injector is asked,
// for a host on the list.
func TestBypassRefusesBadHellos(t *testing.T) {
	ech := [2][]byte{be16(0xfe0d), {1, 2, 3}}
	cases := map[string]struct {
		hello  []byte
		status string
		reason string
	}{
		"sni differs":   {realHello(t, "other.example.com"), wire.StatusReset, ReasonTLSNameDiffers},
		"no sni":        {craftedHello([2][]byte{be16(0x000a), {0, 2, 0, 0x1d}}), wire.StatusReset, "no server name"},
		"two names":     {craftedHello([2][]byte{be16(0), sniData("api.example.com", "api.example.com")}), wire.StatusReset, "exactly one"},
		"ech":           {craftedHello([2][]byte{be16(0), sniData("api.example.com")}, ech), wire.StatusReset, "encrypted"},
		"malformed":     {append([]byte{0x16, 3, 1, 0, 6}, 1, 0, 0, 2, 3, 3), wire.StatusReset, "malformed"},
		"oversized":     {[]byte{0x16, 3, 1, 0x40, 0x01}, wire.StatusReset, "larger than 16384"},
		"not tls":       {[]byte("\x00\x01\x02\x03\x04\x05\x06\x07"), wire.StatusReset, ReasonNotSupported},
		"split records": {craftedHelloSplit(), wire.StatusReset, "does not fit"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, bypassStart(wire.ModeOpen, []string{"*.example.com"}, nil))
			h.inj.bypass = (&relayInjector{want: 1}).serve("")
			guest, id := h.dial("api.example.com", 443)
			writeSlowly(guest, tc.hello)
			rec := h.connectionRecord(id)
			if rec.Status != tc.status {
				t.Fatalf("status %q reason %q", rec.Status, rec.Reason)
			}
			mustContain(t, rec.Reason, tc.reason)
			if rec.Visibility == wire.VisibilityMetadataOnly || rec.Reason == ReasonBypass {
				t.Fatalf("record %+v", rec)
			}
			if n := len(h.inj.requests()); n != 0 {
				t.Fatalf("av-injector got %d streams", n)
			}
		})
	}
}

// craftedHelloSplit is a handshake that announces more bytes than its one
// record holds.
func craftedHelloSplit() []byte {
	b := craftedHello([2][]byte{be16(0), sniData("api.example.com")})
	b[6], b[7], b[8] = 0, 0x40, 0
	return b
}

// A hello that does not arrive in time ends the stream at the limit, as the
// sniffer ends every stream (reset, "time limit"); the limit is the
// configured one, so the test needs no short wall-clock bound.
func TestBypassSlowHelloTimesOut(t *testing.T) {
	hello := realHello(t, "api.example.com")
	h := newHarness(t, bypassStart(wire.ModeOpen, []string{"*.example.com"}, nil),
		func(c *Config) { c.HelloTimeout = 50 * time.Millisecond })
	h.inj.bypass = (&relayInjector{want: len(hello)}).serve("")
	guest, id := h.dial("api.example.com", 443)
	writeSlowly(guest, hello[:20])
	rec := h.connectionRecord(id)
	if rec.Status != wire.StatusReset || rec.Visibility == wire.VisibilityMetadataOnly {
		t.Fatalf("record %+v", rec)
	}
	mustContain(t, rec.Reason, "time limit")
	if n := len(h.inj.requests()); n != 0 {
		t.Fatalf("av-injector got %d streams", n)
	}
}

// A host not on the list is still ended with the run CA and inspected, and
// so is a host of the list on any port but 443.
func TestBypassOnlyListedHostsOnPort443(t *testing.T) {
	cases := []struct {
		name string
		port uint16
	}{{"other.org", 443}, {"api.example.com", 8443}, {"api.example.com", 80}, {"example.com", 443}}
	for _, tc := range cases {
		h := newHarness(t, bypassStart(wire.ModeOpen, []string{"*.example.com"}, nil))
		h.inj.bypass = (&relayInjector{want: 1}).serve("")
		guest, id := h.dial(tc.name, tc.port)
		tc2, err := h.tlsClient(guest, tc.name)
		if err != nil {
			t.Fatalf("%s:%d: TLS was not ended by the proxy: %v", tc.name, tc.port, err)
		}
		_ = tc2.Close()
		rec := h.connectionRecord(id)
		if rec.Visibility != wire.VisibilityInspected || rec.Reason == ReasonBypass {
			t.Fatalf("%s:%d: record %+v", tc.name, tc.port, rec)
		}
		if len(bypassHeads(h)) != 0 {
			t.Fatalf("%s:%d: a bypass stream was opened", tc.name, tc.port)
		}
	}
}

// deny wins over the list, and in allowlist mode a host of the list must
// also be allowed.
func TestBypassDenyAndAllowlistWin(t *testing.T) {
	cases := []struct {
		label  string
		start  *wire.Start
		host   string
		relay  bool
		reason string
	}{
		{"denied", bypassStart(wire.ModeOpen, []string{"*.example.com"}, []string{"bad.example.com"}),
			"bad.example.com", false, "always-blocked by run.network.deny"},
		{"denied by wildcard", bypassStart(wire.ModeOpen, []string{"*.example.com"}, []string{"*.example.com"}),
			"api.example.com", false, "always-blocked"},
		{"allowlist, no rule", bypassStart(wire.ModeAllowlist, []string{"*.example.com"}, nil, hostWide("r1", "good.example.com")),
			"other.example.com", false, "no rule matches"},
		{"allowlist, rule on another port", bypassStart(wire.ModeAllowlist, []string{"*.example.com"}, nil,
			wire.Rule{ID: "r1", Protocol: "http", Host: "api.example.com", Port: 8443, MaxRequestBytes: wire.DefaultMaxRequestBytes}),
			"api.example.com", false, "no rule matches"},
		{"allowlist, allowed", bypassStart(wire.ModeAllowlist, []string{"*.example.com"}, nil, hostWide("r1", "good.example.com")),
			"good.example.com", true, ""},
	}
	for _, tc := range cases {
		hello := realHello(t, tc.host)
		h := newHarness(t, tc.start)
		h.inj.bypass = (&relayInjector{want: len(hello)}).serve("ok")
		guest, id := h.dial(tc.host, 443)
		writeSlowly(guest, hello)
		if tc.relay {
			_ = guest.SetReadDeadline(time.Now().Add(10 * time.Second))
			if got, _ := io.ReadAll(guest); string(got) != "ok" {
				t.Fatalf("%s: guest read %q", tc.label, got)
			}
		}
		if tc.relay {
			h.noConnectionRecord(id)
			continue
		}
		rec := h.connectionRecord(id)
		if rec.Status != wire.StatusBlocked || rec.Visibility != wire.VisibilityBlocked {
			t.Fatalf("%s: record %+v", tc.label, rec)
		}
		mustContain(t, rec.Reason, ReasonBypassRefused, tc.reason)
		if n := len(h.inj.requests()); n != 0 {
			t.Fatalf("%s: av-injector got %d streams", tc.label, n)
		}
	}
}

// When av-injector refuses (its firewall, its guard), no byte of the guest
// goes to it, the stream ends, and av-injector's record is the only one.
func TestBypassInjectorRefusal(t *testing.T) {
	hello := realHello(t, "api.example.com")
	h := newHarness(t, bypassStart(wire.ModeOpen, []string{"*.example.com"}, nil))
	var after []byte
	var mu sync.Mutex
	h.inj.bypass = func(c net.Conn, br *bufio.Reader, _ InjectorHeader) {
		_, _ = c.Write([]byte{BypassRefused})
		_ = c.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
		b, _ := io.ReadAll(br)
		mu.Lock()
		after = b
		mu.Unlock()
	}
	guest, id := h.dial("api.example.com", 443)
	writeSlowly(guest, hello)
	_ = guest.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.ReadAll(guest); err != nil {
		t.Fatalf("guest read: %v", err)
	}
	h.noConnectionRecord(id)
	mu.Lock()
	defer mu.Unlock()
	if len(after) != 0 {
		t.Fatalf("%d guest bytes went to av-injector after a refusal", len(after))
	}
}

// The list uses the rule meaning of a host pattern, never more. A trailing
// dot is the same name, as it is for a rule.
func TestOnBypassListMatchesLikeARule(t *testing.T) {
	list := []string{"*.example.com", "exact.org"}
	yes := []string{"a.example.com", "a.b.example.com", "exact.org", "EXACT.org", "a.example.com."}
	no := []string{"example.com", "badexample.com", "sub.exact.org", "exact.org.evil", "localhost",
		"93.184.216.34", "", "*.example.com"}
	for _, h := range yes {
		if !OnBypassList(list, h) {
			t.Errorf("%q not matched", h)
		}
	}
	for _, h := range no {
		if OnBypassList(list, h) {
			t.Errorf("%q matched", h)
		}
	}
	if OnBypassList(nil, "a.example.com") || Bypassed(list, "a.example.com", 8443) {
		t.Error("matched without a list or off port 443")
	}
}

// A bypass header names a host on port 443 and no rule and no slot.
func TestBypassHeaderForm(t *testing.T) {
	good := InjectorHeader{RunID: testRunID, Scheme: SchemeBypass, Host: "api.example.com", Port: 443}
	b, err := good.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	if back, err := UnmarshalInjectorHeader(b); err != nil || back != good {
		t.Fatalf("%+v %v", back, err)
	}
	bad := []InjectorHeader{
		{RunID: testRunID, Scheme: SchemeBypass, Host: "api.example.com", Port: 8443},
		{RunID: testRunID, Scheme: SchemeBypass, Host: "api.example.com", Port: 443, RuleID: "r1"},
		{RunID: testRunID, Scheme: SchemeBypass, Host: "api.example.com", Port: 443, RuleID: "r1", Slot: "s"},
		{RunID: testRunID, Scheme: SchemeBypass, Host: "93.184.216.34", Port: 443},
	}
	for _, h := range bad {
		if _, err := h.Marshal(); err == nil {
			t.Errorf("accepted %+v", h)
		}
	}
}
