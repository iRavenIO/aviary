package streamread

import (
	"bytes"
	"compress/gzip"
	"errors"
	"io"
	"strings"
	"testing"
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
		{[]string{"zstd"}, "", `"zstd"`},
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
