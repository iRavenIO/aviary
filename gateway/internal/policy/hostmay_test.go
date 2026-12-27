package policy

import "testing"

func TestHostMayBeAllowed(t *testing.T) {
	p := Policy{Mode: ModeAllowlist, Deny: []string{"bad.example.com"}, Rules: []Rule{
		{ID: "a", Protocol: ProtocolHTTP, Host: "docs.example.com", Paths: []string{"/only/**"}},
		{ID: "b", Protocol: ProtocolHTTP, Host: "*.wild.example.com", Port: 8443},
		{ID: "c", Protocol: ProtocolHTTP, Host: "bad.example.com"},
	}}
	for _, tc := range []struct {
		scheme, host string
		port         int
		want         bool
	}{
		{"https", "docs.example.com", 443, true}, // a path rule still allows the connection
		{"http", "docs.example.com", 80, true},
		{"https", "docs.example.com", 8443, false},
		{"https", "x.wild.example.com", 8443, true},
		{"https", "x.wild.example.com", 443, false},
		{"https", "other.example.com", 443, false},
		{"https", "bad.example.com", 443, false},
		{"https", "10.0.0.1", 443, false},
		{"https", "localhost", 443, false},
		{"https", "", 443, false},
		{"ftp", "docs.example.com", 21, false},
	} {
		if got := HostMayBeAllowed(p, tc.scheme, tc.host, tc.port); got != tc.want {
			t.Errorf("%v: %v", tc, got)
		}
	}
	// an unreadable deny entry closes everything
	p.Deny = []string{"not a host"}
	if HostMayBeAllowed(p, "https", "docs.example.com", 443) {
		t.Error("an unreadable deny entry let a host through")
	}
}
