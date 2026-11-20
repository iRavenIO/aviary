//go:build aviary_devrelay

package devrelay

import (
	"context"
	"errors"
	"net"
	"strings"
	"time"

	"github.com/miekg/dns"
)

// answerTTL is the time to live of every answer. Spec is silent for M1: 60
// seconds, the TTL spec 10.3 gives the synthetic answers of M3.
const answerTTL = 60

// serveDNS answers the queries of one DNS flow until it is idle for dnsIdle.
func (r *Relay) serveDNS(conn net.Conn) {
	defer func() { _ = conn.Close() }()
	buf := make([]byte, dns.MaxMsgSize)
	for {
		if err := conn.SetReadDeadline(time.Now().Add(dnsIdle)); err != nil {
			return
		}
		count, err := conn.Read(buf)
		if err != nil {
			return
		}
		reply := r.answer(buf[:count])
		if reply == nil {
			continue
		}
		if _, err := conn.Write(reply); err != nil {
			return
		}
	}
}

// answer builds the reply to one query, or nil for a message that is not a
// query at all.
func (r *Relay) answer(query []byte) []byte {
	q := new(dns.Msg)
	if err := q.Unpack(query); err != nil || q.Response {
		return nil
	}
	resp := new(dns.Msg)
	resp.SetReply(q)
	resp.RecursionAvailable = true
	size := dns.MinMsgSize
	if opt := q.IsEdns0(); opt != nil && int(opt.UDPSize()) > size {
		size = int(opt.UDPSize())
	}
	switch {
	case q.Opcode != dns.OpcodeQuery:
		resp.Rcode = dns.RcodeNotImplemented
	case len(q.Question) != 1 || q.Question[0].Qclass != dns.ClassINET:
		resp.Rcode = dns.RcodeFormatError
	default:
		r.resolveInto(resp, q.Question[0])
	}
	resp.Truncate(size)
	out, err := resp.Pack()
	if err != nil {
		return nil
	}
	return out
}

// resolveInto fills resp for one question. Only A queries are looked up.
// AAAA gets an empty answer, since the guest has no IPv6 (spec 10.3), and so
// do HTTPS and SVCB (amendment B4). Spec is silent for M1 on other types:
// they get an empty answer too.
func (r *Relay) resolveInto(resp *dns.Msg, question dns.Question) {
	if question.Qtype != dns.TypeA {
		return
	}
	name := strings.ToLower(strings.TrimSuffix(question.Name, "."))
	ctx, cancel := context.WithTimeout(context.Background(), resolveTimeout)
	defer cancel()
	addrs, err := r.Resolve(ctx, name)
	if err != nil {
		var dnsErr *net.DNSError
		if errors.As(err, &dnsErr) && dnsErr.IsNotFound {
			resp.Rcode = dns.RcodeNameError
			return
		}
		r.Logger.Info("dns lookup failed", "name", name, "reason", err.Error())
		resp.Rcode = dns.RcodeServerFailure
		return
	}
	for _, addr := range addrs {
		addr = addr.Unmap()
		if !addr.Is4() {
			continue
		}
		// An address the relay would refuse is left out of the answer, so the
		// guest never learns a local address through a name.
		if err := r.Guard.Check(addr); err != nil {
			r.Logger.Info("dns answer left out", "name", name, "address", addr.String(), "reason", err.Error())
			continue
		}
		resp.Answer = append(resp.Answer, &dns.A{
			Hdr: dns.RR_Header{Name: question.Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: answerTTL},
			A:   net.IP(addr.AsSlice()),
		})
	}
}
