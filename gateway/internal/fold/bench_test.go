package fold

import (
	"fmt"
	"strings"
	"testing"
)

// benchBody is about 2 MiB with 4,000 messages, in the shape of an agent
// loop.
func benchBody() []byte {
	msgs := []string{userText("task")}
	for i := 0; len(msgs) < 3999; i++ {
		msgs = append(msgs,
			fmt.Sprintf(`{"role":"assistant","content":[{"type":"text","text":"working %d"},{"type":"tool_use","id":"toolu_%d","name":"Read","input":{"file_path":"/work/f%d.go"}}]}`, i, i, i),
			fmt.Sprintf(`{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_%d","content":%s}]}`, i, js(strings.Repeat("o", 820))))
		if i%20 == 19 {
			msgs = append(msgs, `{"role":"assistant","content":[{"type":"text","text":"done"}]}`, userText(fmt.Sprintf("next %d", i)))
		}
	}
	msgs = append(msgs, userText("last"))
	return bodyWith(msgs[:4000], 3)
}

func BenchmarkScanApply(b *testing.B) {
	body := benchBody()
	b.SetBytes(int64(len(body)))
	b.ReportAllocs()
	for b.Loop() {
		l, ok := Scan(body)
		if !ok {
			b.Fatal("Scan failed")
		}
		ks := Boundaries(l, MinKeepTurns)
		if _, _, ok := Apply(body, l, ks[len(ks)-1], ModeModel); !ok {
			b.Fatal("Apply failed")
		}
	}
}

func TestBenchBodySize(t *testing.T) {
	body := benchBody()
	l, ok := Scan(body)
	if !ok || len(l.Messages) != 4000 || len(body) < 2<<20-64<<10 || len(body) > 2<<20+64<<10 {
		t.Fatalf("bench body %d bytes, %d messages", len(body), len(l.Messages))
	}
}

// Scan refuses a body over MaxBodyBytes or with more than MaxMessages
// messages, and takes one at the bounds.
func TestScanBounds(t *testing.T) {
	msgs := make([]string, MaxMessages)
	for i := range msgs {
		msgs[i] = `{"role":"user","content":"a"}`
	}
	body := []byte(`{"messages":[` + strings.Join(msgs, ",") + `]}`)
	if _, ok := Scan(body); !ok {
		t.Fatal("a body with MaxMessages messages was refused")
	}
	body = []byte(`{"messages":[` + strings.Join(append(msgs, msgs[0]), ",") + `]}`)
	if _, ok := Scan(body); ok {
		t.Fatal("a body over MaxMessages was read")
	}
	pad := func(n int) []byte {
		head := `{"messages":[{"role":"user","content":"a"}],"metadata":"`
		return []byte(head + strings.Repeat("x", n-len(head)-2) + `"}`)
	}
	if _, ok := Scan(pad(MaxBodyBytes)); !ok {
		t.Fatal("a body of MaxBodyBytes was refused")
	}
	if _, ok := Scan(pad(MaxBodyBytes + 1)); ok {
		t.Fatal("a body over MaxBodyBytes was read")
	}
}
