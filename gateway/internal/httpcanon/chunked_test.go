package httpcanon

import (
	"bufio"
	"io"
	"strings"
	"testing"
	"time"
)

func TestChunkedDecode(t *testing.T) {
	br := reader("5\r\nhello\r\n00A\r\n0123456789\r\n0\r\nX-Trailer: dropped\r\n\r\nNEXT")
	got := readAll(t, NewChunkedReader(br, NoLimit))
	if string(got) != "hello0123456789" {
		t.Fatalf("got %q", got)
	}
	rest, _ := br.Peek(4)
	if string(rest) != "NEXT" {
		t.Fatalf("decoder read past the body: %q", rest)
	}
}

func TestChunkedRefusals(t *testing.T) {
	bigTrailer := "0\r\n" + strings.Repeat("x-t: "+strings.Repeat("a", 1000)+"\r\n", 20) + "\r\n"
	cases := []struct {
		name string
		raw  string
		max  int64
		want Reason
	}{
		{"extension", "5;ext=1\r\nhello\r\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"trailing space", "5 \r\nhello\r\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"leading space", " 5\r\nhello\r\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"0x prefix", "0x5\r\nhello\r\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"plus sign", "+5\r\nhello\r\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"empty size", "\r\nhello\r\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"not hex", "g\r\nhello\r\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"size too long", strings.Repeat("0", MaxChunkSizeDigits) + "1\r\nx\r\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"size overflow", "ffffffffffffffffff\r\n", NoLimit, ReasonBadChunk},
		{"size line too long", strings.Repeat("0", MaxChunkLineBytes) + "\r\n", NoLimit, ReasonBadChunk},
		{"bare LF size", "5\nhello\r\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"bare CR size", "5\r\r\nhello\r\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"data longer than size", "5\r\nhelloX\r\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"data then bare LF", "5\r\nhello\n0\r\n\r\n", NoLimit, ReasonBadChunk},
		{"trailer bare LF", "0\r\nX-T: a\n\r\n", NoLimit, ReasonBareLF},
		{"trailer folding", "0\r\nX-T: a\r\n b\r\n\r\n", NoLimit, ReasonFolding},
		{"trailer too large", bigTrailer, NoLimit, ReasonHeaderTooLarge},
		{"truncated data", "5\r\nhel", NoLimit, ReasonTruncated},
		{"truncated after data", "5\r\nhello", NoLimit, ReasonTruncated},
		{"truncated before chunk", "5\r\nhello\r\n", NoLimit, ReasonTruncated},
		{"truncated trailer", "0\r\n", NoLimit, ReasonTruncated},
		{"over max", "5\r\nhello\r\n5\r\nworld\r\n0\r\n\r\n", 8, ReasonBodyTooLarge},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := readAllErr(NewChunkedReader(reader(tc.raw), tc.max))
			wantReason(t, err, tc.want)
		})
	}
}

// TestChunkedStreams shows a chunk is handed on before the next one is
// sent, through an in-memory pipe.
func TestChunkedStreams(t *testing.T) {
	pr, pw := io.Pipe()
	defer func() { _ = pr.Close() }()
	cr := NewChunkedReader(bufio.NewReader(pr), NoLimit)
	go func() {
		_, _ = io.WriteString(pw, "6\r\nevent1\r\n")
	}()
	buf := make([]byte, 64)
	got := make(chan string, 1)
	go func() {
		n, _ := cr.Read(buf)
		got <- string(buf[:n])
	}()
	select {
	case s := <-got:
		if s != "event1" {
			t.Fatalf("got %q", s)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("first chunk held back")
	}
	_ = pw.Close()
}
