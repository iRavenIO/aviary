package sniff

import (
	"bytes"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/tlsmint"
)

// FuzzSniff checks, for any input and any chunking, that the sniffer never panics, never reads
// past MaxPrefix, agrees with Classify, and only returns a server name that is a valid host name.
func FuzzSniff(f *testing.F) {
	f.Add(captureHello(f, "api.example.com"), uint8(3))
	f.Add(hello(sniExt("a.example.com")), uint8(1))
	f.Add(hello(sniExt("a.com"), ext{0xfe0d, []byte{0}}), uint8(9))
	f.Add([]byte("GET / HTTP/1.1\r\n"), uint8(2))
	f.Add([]byte("PRI * HTTP/2.0\r\n"), uint8(5))
	f.Add([]byte{0x16, 3, 1, 0x40, 0x00, 1, 0, 0x3f, 0xfc}, uint8(4))
	f.Add([]byte{}, uint8(0))
	f.Fuzz(func(t *testing.T, data []byte, chunk uint8) {
		kind, name, need, err := Classify(data)
		if need < 0 || need > MaxPrefix || (need != 0 && need <= len(data)) {
			t.Fatalf("need %d for %d bytes", need, len(data))
		}
		if err != nil && (need != 0 || name != "") {
			t.Fatalf("error with need %d name %q", need, name)
		}
		if name != "" {
			if kind != KindTLS {
				t.Fatalf("name for kind %v", kind)
			}
			if c, herr := tlsmint.CanonicalHostName(name); herr != nil || c != name {
				t.Fatalf("server name %q not canonical: %v", name, herr)
			}
		}

		c := &chunkConn{data: append([]byte{}, data...), chunk: int(chunk%64) + 1}
		res, serr := Sniff(c, time.Second)
		if c.total > MaxPrefix || len(res.Prefix) > MaxPrefix || c.maxAsked > MaxPrefix {
			t.Fatalf("read %d, asked %d", c.total, c.maxAsked)
		}
		if !bytes.HasPrefix(data, res.Prefix) {
			t.Fatal("prefix is not the start of the stream")
		}
		if serr == nil {
			k2, n2, need2, e2 := Classify(res.Prefix)
			if k2 != res.Kind || n2 != res.ServerName || need2 != 0 || e2 != nil {
				t.Fatalf("Sniff and Classify disagree")
			}
		}
	})
}
