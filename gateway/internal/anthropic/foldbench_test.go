package anthropic

import (
	"fmt"
	"strings"
	"testing"
)

// BenchmarkReadRequestKey reads a body of about 2 MiB with 4,000 messages.
func BenchmarkReadRequestKey(b *testing.B) {
	msgs := []string{userMsg("task")}
	for i := 0; len(msgs) < 4000; i++ {
		msgs = append(msgs, asstMsg(fmt.Sprintf("working %d", i)), userMsg(strings.Repeat("o", 900)))
	}
	body := reqJSON("s", true, msgs[:4000]...)
	b.SetBytes(int64(len(body)))
	b.ReportAllocs()
	for b.Loop() {
		if _, ok := ReadRequestKey(body, 5000); !ok {
			b.Fatal("refused")
		}
	}
}
