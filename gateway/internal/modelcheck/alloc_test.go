package modelcheck

import (
	"runtime"
	"strings"
	"testing"
)

// nearLimit returns a body just under MaxBodyBytes built from head, as many
// copies of item as fit (joined by sep), and tail.
func nearLimit(head, item, sep, tail string) []byte {
	room := MaxBodyBytes - 64 - len(head) - len(tail)
	n := room / (len(item) + len(sep))
	var b strings.Builder
	b.Grow(MaxBodyBytes)
	b.WriteString(head)
	for i := 0; i < n; i++ {
		if i > 0 {
			b.WriteString(sep)
		}
		b.WriteString(item)
	}
	b.WriteString(tail)
	return []byte(b.String())
}

// wideArrays returns a body of nested arrays of numbers: each inner array
// holds MaxArrayItems-1 zeros, so no single array passes the item limit.
func wideArrays() []byte {
	inner := "[" + strings.TrimSuffix(strings.Repeat("0,", MaxArrayItems-1), ",") + "]"
	return nearLimit(blockHead+`{"type":"text","text":"x","x":[`, inner, ",", `]}]}]}`)
}

const blockHead = `{"model":"m","max_tokens":1,"messages":[{"role":"user","content":[`

// manyObjects returns a body of many small content blocks spread over many
// messages, each message under the array item limit.
func manyObjects() []byte {
	block := `{"type":"text","text":"a","k":{"a":1}}`
	per := 10_000
	msg := `{"role":"user","content":[` + strings.TrimSuffix(strings.Repeat(block+",", per), ",") + `]}`
	return nearLimit(`{"model":"m","max_tokens":1,"messages":[`, msg, ",", `]}`)
}

func hugeString() []byte {
	head := blockHead + `{"type":"image","source":{"type":"base64","media_type":"image/png","data":"`
	tail := `"}}]}]}`
	return nearLimit(head, strings.Repeat("QUJD", 1024), "", tail)
}

// allocOf returns the bytes allocated by one CheckBody call.
func allocOf(sc *Schema, body []byte) (uint64, Result) {
	runtime.GC()
	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	r := sc.CheckBody(body)
	runtime.ReadMemStats(&after)
	return after.TotalAlloc - before.TotalAlloc, r
}

// TestAllocationBounded is the negative test for review finding B2-1: a body
// near the size limit must not make the checker allocate more than three
// times its size. The tree parser allocated about 6.4 GB for 32 MiB.
func TestAllocationBounded(t *testing.T) {
	if testing.Short() {
		t.Skip("builds 32 MiB bodies")
	}
	sc := loadShipped(t).Schema("anthropic-messages")
	cases := []struct {
		name string
		body []byte
	}{
		{"one huge string", hugeString()},
		{"huge array of small numbers", wideArrays()},
		{"many small objects", manyObjects()},
	}
	for _, tc := range cases {
		if len(tc.body) < MaxBodyBytes-1<<20 || len(tc.body) > MaxBodyBytes {
			t.Fatalf("%s: body is %d bytes, want near %d", tc.name, len(tc.body), MaxBodyBytes)
		}
		got, r := allocOf(sc, tc.body)
		t.Logf("%s: body %d bytes, allocated %d bytes (%.2fx)", tc.name, len(tc.body), got, float64(got)/float64(len(tc.body)))
		if !r.Allowed {
			t.Errorf("%s: denied: %+v", tc.name, r)
		}
		if limit := 3 * uint64(len(tc.body)); got > limit {
			t.Errorf("%s: allocated %d bytes, limit %d", tc.name, got, limit)
		}
	}
}

func BenchmarkCheckBody(b *testing.B) {
	sc := loadShipped(b).Schema("anthropic-messages")
	for _, bc := range []struct {
		name string
		body []byte
	}{
		{"valid", []byte(validMessages)},
		{"huge-string", hugeString()},
		{"wide-arrays", wideArrays()},
		{"many-objects", manyObjects()},
	} {
		b.Run(bc.name, func(b *testing.B) {
			b.SetBytes(int64(len(bc.body)))
			b.ReportAllocs()
			for b.Loop() {
				if r := sc.CheckBody(bc.body); !r.Allowed {
					b.Fatalf("denied: %+v", r)
				}
			}
		})
	}
}
