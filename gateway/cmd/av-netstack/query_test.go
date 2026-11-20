package main

import (
	"testing"

	"github.com/miekg/dns"
)

// dnsQuery is an A query for localhost, which the Mac answers from its hosts
// file without the network.
func dnsQuery(t *testing.T) []byte {
	t.Helper()
	q := new(dns.Msg)
	q.SetQuestion("localhost.", dns.TypeA)
	b, err := q.Pack()
	if err != nil {
		t.Fatal(err)
	}
	return b
}
