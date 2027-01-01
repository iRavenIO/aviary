package streamread

import (
	"bytes"
	"compress/gzip"
	"errors"
	"io"
	"strconv"
	"strings"
	"testing"

	"github.com/andybalholm/brotli"
	"github.com/klauspost/compress/zstd"
)

func zipped(t testing.TB, text string) []byte {
	t.Helper()
	var b bytes.Buffer
	w := gzip.NewWriter(&b)
	if _, err := io.WriteString(w, text); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func zstdOf(t testing.TB, text string, options ...zstd.EOption) []byte {
	t.Helper()
	w, err := zstd.NewWriter(nil, options...)
	if err != nil {
		t.Fatal(err)
	}
	return w.EncodeAll([]byte(text), nil)
}

func brotliOf(t testing.TB, text string, window int) []byte {
	t.Helper()
	var b bytes.Buffer
	w := brotli.NewWriterOptions(&b, brotli.WriterOptions{Quality: 5, LGWin: window})
	if _, err := io.WriteString(w, text); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func TestCoding(t *testing.T) {
	for _, c := range []struct {
		values []string
		coding string
		err    string
	}{
		{nil, "", ""},
		{[]string{""}, "", ""},
		{[]string{"identity", " Identity "}, "", ""},
		{[]string{"gzip"}, "gzip", ""},
		{[]string{" GZIP\t"}, "gzip", ""},
		{[]string{"identity, gzip"}, "gzip", ""},
		{[]string{"gzip, gzip"}, "", "two encodings"},
		{[]string{"gzip", "gzip"}, "", "two encodings"},
		{[]string{"gzip", "br"}, "", "two encodings"},
		{[]string{"x-gzip"}, "", `"x-gzip"`},
		{[]string{"zstd"}, "zstd", ""},
		{[]string{"identity", "BR"}, "br", ""},
		{[]string{"zstd, br"}, "", "two encodings"},
		{[]string{"brotli"}, "", `"brotli"`},
		{[]string{"compress"}, "", `"compress"`},
		{[]string{strings.Repeat("a", 500)}, "", strings.Repeat("a", 32) + `"`},
	} {
		coding, err := Coding(c.values)
		if coding != c.coding || (err == nil) != (c.err == "") || err != nil && !strings.Contains(err.Error(), c.err) {
			t.Errorf("%q: %q, %v", c.values, coding, err)
		}
	}
}

func TestOpen(t *testing.T) {
	const text = `{"model":"m"}`
	good := zipped(t, text)
	wrongSum := bytes.Clone(good)
	wrongSum[len(wrongSum)-5] ^= 1
	for name, c := range map[string]struct {
		sent []byte
		err  error
	}{
		"whole":           {good, nil},
		"cut short":       {good[:len(good)-1], ErrBodyBroken},
		"only the head":   {good[:10], ErrBodyBroken},
		"nothing":         {nil, ErrBodyBroken},
		"no gzip":         {[]byte(text), ErrBodyBroken},
		"a wrong sum":     {wrongSum, ErrBodyBroken},
		"bytes after it":  {append(bytes.Clone(good), 0), ErrBodyRest},
		"a second member": {append(bytes.Clone(good), zipped(t, "{}")...), ErrBodyRest},
		"short and equal": {zipped(t, strings.Repeat("a", MinOpenedLimit)), nil},
		"far too much":    {zipped(t, strings.Repeat("a", 8<<20)), ErrBodyRatio},
	} {
		got, err := io.ReadAll(Open("gzip", c.sent))
		if !errors.Is(err, c.err) || c.err == nil && err != nil {
			t.Errorf("%s: %v", name, err)
		}
		if name == "whole" && string(got) != text {
			t.Errorf("%s: %q", name, got)
		}
		if limit := max(MinOpenedLimit, MaxOpenedRatio*len(c.sent)); len(got) > limit {
			t.Errorf("%s: %d bytes came out, the limit is %d", name, len(got), limit)
		}
	}
	if got, err := io.ReadAll(Open("", []byte(text))); err != nil || string(got) != text {
		t.Errorf("a body without a coding: %q, %v", got, err)
	}
}

func TestOpenZstdAndBrotli(t *testing.T) {
	const text = `{"model":"m"}`
	long := strings.Repeat("a", 8<<20)
	z := zstdOf(t, text)
	wrongSum := bytes.Clone(z)
	wrongSum[len(wrongSum)-1] ^= 1
	skipped := []byte("\x50\x2a\x4d\x18\x01\x00\x00\x00x")
	b := brotliOf(t, text, 22)
	for name, c := range map[string]struct {
		coding string
		sent   []byte
		err    error
	}{
		"zstd, whole":             {"zstd", z, nil},
		"zstd, no sum":            {"zstd", zstdOf(t, text, zstd.WithEncoderCRC(false)), nil},
		"zstd, cut short":         {"zstd", z[:len(z)-1], ErrBodyBroken},
		"zstd, only the head":     {"zstd", z[:5], ErrBodyBroken},
		"zstd, nothing":           {"zstd", nil, ErrBodyBroken},
		"zstd, no zstd":           {"zstd", []byte(text), ErrBodyBroken},
		"zstd, a wrong sum":       {"zstd", wrongSum, ErrBodyBroken},
		"zstd, bytes after it":    {"zstd", append(bytes.Clone(z), 0), ErrBodyRest},
		"zstd, a second frame":    {"zstd", append(bytes.Clone(z), z...), ErrBodyRest},
		"zstd, a skipped frame":   {"zstd", append(bytes.Clone(z), skipped...), ErrBodyRest},
		"zstd, skipped at first":  {"zstd", append(bytes.Clone(skipped), z...), ErrBodyBroken},
		"zstd, far too much":      {"zstd", zstdOf(t, long), ErrBodyRatio},
		"zstd, a window of 16 MB": {"zstd", zstdOf(t, long+long+"b", zstd.WithWindowSize(16<<20)), ErrBodyWindow},
		"brotli, whole":           {"br", b, nil},
		"brotli, cut short":       {"br", b[:len(b)-1], ErrBodyBroken},
		"brotli, nothing":         {"br", nil, ErrBodyBroken},
		"brotli, no brotli":       {"br", []byte(text), ErrBodyBroken},
		"brotli, a byte after it": {"br", append(bytes.Clone(b), 0), ErrBodyRest},
		"brotli, much after it":   {"br", append(bytes.Clone(b), make([]byte, 100<<10)...), ErrBodyRest},
		"brotli, a second stream": {"br", append(bytes.Clone(b), b...), ErrBodyRest},
		"brotli, far too much":    {"br", brotliOf(t, long, 22), ErrBodyRatio},
	} {
		got, err := io.ReadAll(Open(c.coding, c.sent))
		if !errors.Is(err, c.err) || c.err == nil && (err != nil || string(got) != text) {
			t.Errorf("%s: %q, %v", name, got[:min(len(got), 40)], err)
		}
		if limit := max(MinOpenedLimit, MaxOpenedRatio*len(c.sent)); len(got) > limit {
			t.Errorf("%s: %d bytes came out, the limit is %d", name, len(got), limit)
		}
	}
}

// A body of several blocks, longer than every window and every buffer, comes out as it was.
func TestOpenALongBody(t *testing.T) {
	var s strings.Builder
	for i := range 400_000 {
		s.WriteString(strconv.Itoa(i * i))
	}
	text := s.String()
	for name, c := range map[string]struct {
		coding string
		sent   []byte
	}{
		"gzip":   {"gzip", zipped(t, text)},
		"zstd":   {"zstd", zstdOf(t, text, zstd.WithWindowSize(1<<20))},
		"brotli": {"br", brotliOf(t, text, 18)},
	} {
		if got, err := io.ReadAll(Open(c.coding, c.sent)); err != nil || string(got) != text {
			t.Errorf("%s: %d bytes of %d, %v", name, len(got), len(text), err)
		}
	}
}

func TestWindow(t *testing.T) {
	long := strings.Repeat("ab", 2<<20)
	for window := 10; window <= 24; window++ {
		if got := Window("br", brotliOf(t, "text", window)); got != 1<<window {
			t.Errorf("brotli with %d bits: %d", window, got)
		}
	}
	for name, c := range map[string]struct {
		coding string
		sent   []byte
		want   int64
	}{
		"gzip":            {"gzip", zipped(t, "text"), 0},
		"as it is":        {"", []byte("text"), 0},
		"zstd":            {"zstd", zstdOf(t, long, zstd.WithWindowSize(1<<20)), 1 << 20},
		"zstd, one piece": {"zstd", zstdOf(t, "text", zstd.WithSingleSegment(true)), 4},
		"no zstd":         {"zstd", []byte("text"), 0},
		"no brotli":       {"br", []byte{0x11}, 0},
		"no byte":         {"br", nil, 0},
	} {
		if got := Window(c.coding, c.sent); got != c.want {
			t.Errorf("%s: %d, not %d", name, got, c.want)
		}
	}
}

// No zstd or brotli body opens to more than its limit, and a zstd body that opens reads the same when it is opened at once.
func FuzzOpenZstdAndBrotli(f *testing.F) {
	f.Add(true, zstdOf(f, `{"a":1}`))
	f.Add(true, append(zstdOf(f, "a"), zstdOf(f, "b")...))
	f.Add(true, zstdOf(f, strings.Repeat("ab", 4000), zstd.WithEncoderCRC(false)))
	f.Add(false, brotliOf(f, `{"a":1}`, 22))
	f.Add(false, brotliOf(f, strings.Repeat("ab", 4000), 10))
	whole, err := zstd.NewReader(nil, zstd.WithDecoderConcurrency(1), zstd.WithDecoderMaxMemory(64<<20))
	if err != nil {
		f.Fatal(err)
	}
	f.Fuzz(func(t *testing.T, isZstd bool, sent []byte) {
		coding := "br"
		if isZstd {
			coding = "zstd"
		}
		got, err := io.ReadAll(Open(coding, sent))
		if len(got) > max(MinOpenedLimit, MaxOpenedRatio*len(sent)) {
			t.Fatalf("%d bytes from %d", len(got), len(sent))
		}
		if err != nil || !isZstd {
			return
		}
		if all, err := whole.DecodeAll(sent, nil); err != nil || !bytes.Equal(all, got) {
			t.Fatalf("another reader finds %d bytes, not %d: %v", len(all), len(got), err)
		}
	})
}

// What opens without an error is one gzip member that holds exactly those bytes, and never more than the limit.
func FuzzOpen(f *testing.F) {
	f.Add(zipped(f, `{"a":1}`))
	f.Add(append(zipped(f, "a"), zipped(f, "b")...))
	f.Add([]byte("\x1f\x8b\x08\x00"))
	f.Fuzz(func(t *testing.T, sent []byte) {
		got, err := io.ReadAll(Open("gzip", sent))
		if len(got) > max(MinOpenedLimit, MaxOpenedRatio*len(sent)) {
			t.Fatalf("%d bytes from %d", len(got), len(sent))
		}
		if err != nil {
			return
		}
		z, err := gzip.NewReader(bytes.NewReader(sent))
		if err != nil {
			t.Fatal(err)
		}
		all, err := io.ReadAll(z)
		if err != nil || !bytes.Equal(all, got) {
			t.Fatalf("another reader finds %d bytes, not %d: %v", len(all), len(got), err)
		}
	})
}
