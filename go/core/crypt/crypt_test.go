package crypt

import (
	"bytes"
	"crypto/rand"
	"errors"
	"io"
	"testing"
	"testing/iotest"
)

func written(t testing.TB, content []byte) (sealed, key []byte) {
	t.Helper()
	var out bytes.Buffer
	w, key, err := NewWriter(&out)
	if err != nil {
		t.Fatal(err)
	}
	// In uneven pieces, so that the borders of the pieces are not the ones of the chunks.
	for rest := content; len(rest) > 0; {
		n := min(len(rest), 40_001)
		if _, err := w.Write(rest[:n]); err != nil {
			t.Fatal(err)
		}
		rest = rest[n:]
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return out.Bytes(), key
}

func opened(sealed, key []byte) ([]byte, error) {
	r, err := NewReader(bytes.NewReader(sealed), key)
	if err != nil {
		return nil, err
	}
	return io.ReadAll(r)
}

func chance(n int) []byte {
	out := make([]byte, n)
	_, _ = rand.Read(out)
	return out
}

func TestAContentComesBack(t *testing.T) {
	for _, size := range []int{0, 1, chunkSize - 1, chunkSize, chunkSize + 1, 3 * chunkSize, 3*chunkSize + 5} {
		content := chance(size)
		sealed, key := written(t, content)
		if int64(len(sealed)) != Size(int64(size)) {
			t.Errorf("%d bytes take %d and not %d", size, len(sealed), Size(int64(size)))
		}
		if got, err := opened(sealed, key); err != nil || !bytes.Equal(got, content) {
			t.Errorf("%d bytes: %v", size, err)
		}
		r, _ := NewReader(iotest.OneByteReader(bytes.NewReader(sealed)), key)
		if got, err := io.ReadAll(iotest.HalfReader(r)); err != nil || !bytes.Equal(got, content) {
			t.Errorf("%d bytes in small pieces: %v", size, err)
		}
	}
}

func TestWhatWasTouchedDoesNotOpen(t *testing.T) {
	const whole = chunkSize + tagSize
	content := chance(3*chunkSize + 100)
	sealed, key := written(t, content)
	chunk := func(i int) []byte { return sealed[i*whole : min((i+1)*whole, len(sealed))] }
	even, evenKey := written(t, content[:2*chunkSize])
	other, _ := written(t, content)
	flipped := func(at int) []byte {
		out := bytes.Clone(sealed)
		out[at] ^= 1
		return out
	}
	for name, c := range map[string]struct{ sealed, key []byte }{
		"nothing":                       {nil, key},
		"cut at the border of a chunk":  {sealed[:2*whole], key},
		"cut in a chunk":                {sealed[:2*whole+50], key},
		"cut by a byte":                 {sealed[:len(sealed)-1], key},
		"cut to less than a tag":        {sealed[:whole+3], key},
		"a full last chunk cut off":     {even[:whole], evenKey},
		"a bit in the first chunk":      {flipped(0), key},
		"a bit in the last tag":         {flipped(len(sealed) - 1), key},
		"two chunks changed places":     {bytes.Join([][]byte{chunk(1), chunk(0), chunk(2), chunk(3)}, nil), key},
		"a chunk taken out":             {bytes.Join([][]byte{chunk(0), chunk(2), chunk(3)}, nil), key},
		"a chunk twice":                 {bytes.Join([][]byte{chunk(0), chunk(0), chunk(1), chunk(2), chunk(3)}, nil), key},
		"something behind it":           {append(bytes.Clone(sealed), 0), key},
		"the same content, another key": {other, key},
	} {
		got, err := opened(c.sealed, c.key)
		if !errors.Is(err, ErrDamaged) {
			t.Errorf("%s: %v", name, err)
		}
		if !bytes.HasPrefix(content, got) {
			t.Errorf("%s: a byte came out that was not checked", name)
		}
	}
}

// An empty chunk at the end of a content that is not empty is not what a Writer makes, so two texts would stand
// for one content.
func TestAnEmptyLastChunkIsForAnEmptyContentOnly(t *testing.T) {
	var out bytes.Buffer
	w, key, _ := NewWriter(&out)
	_, _ = w.Write(chance(chunkSize))
	w.flush()
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := opened(out.Bytes(), key); !errors.Is(err, ErrDamaged) {
		t.Error(err)
	}
}

func TestAWrittenChunkIsNeverWrittenAgain(t *testing.T) {
	broken := errors.New("the disk is full")
	var calls int
	w, _, _ := NewWriter(writerFunc(func(p []byte) (int, error) { calls++; return 0, broken }))
	_, first := w.Write(chance(3 * chunkSize))
	_, second := w.Write([]byte("x"))
	if !errors.Is(first, broken) || !errors.Is(second, broken) || !errors.Is(w.Close(), broken) || calls != 1 {
		t.Errorf("%v %v, %d calls", first, second, calls)
	}
	good, _, _ := NewWriter(io.Discard)
	_ = good.Close()
	if _, err := good.Write([]byte("x")); err == nil || good.Close() == nil {
		t.Error("a closed content was written")
	}
	_, one, _ := NewWriter(io.Discard)
	_, two, _ := NewWriter(io.Discard)
	if bytes.Equal(one, two) {
		t.Error("two writings have one key")
	}
}

type writerFunc func([]byte) (int, error)

func (f writerFunc) Write(p []byte) (int, error) { return f(p) }

func TestTheNoncesOfAContentDiffer(t *testing.T) {
	seen := map[nonce]bool{}
	var n nonce
	for range 70_000 {
		if seen[n] {
			t.Fatal("a nonce came twice")
		}
		seen[n] = true
		n.next()
	}
	if n[nonceSize-1] != 0 {
		t.Error("the count reached the byte of the last chunk")
	}
}

func TestAWrappedKeyIsBoundToWhatItIs(t *testing.T) {
	k, err := OpenKey(NewKey())
	if err != nil {
		t.Fatal(err)
	}
	stranger, _ := OpenKey(NewKey())
	secret := NewKey()
	wrapped := k.Wrap(secret, "run A")
	if len(wrapped) != len(secret)+WrapOverhead {
		t.Error(len(wrapped))
	}
	if got, err := k.Unwrap(wrapped, "run A"); err != nil || !bytes.Equal(got, secret) {
		t.Error(err)
	}
	if bytes.Equal(wrapped, k.Wrap(secret, "run A")) {
		t.Error("two wrappings have one nonce")
	}
	changed := bytes.Clone(wrapped)
	changed[20] ^= 1
	for name, f := range map[string]func() ([]byte, error){
		"another run": func() ([]byte, error) { return k.Unwrap(wrapped, "run B") },
		"another key": func() ([]byte, error) { return stranger.Unwrap(wrapped, "run A") },
		"a bit":       func() ([]byte, error) { return k.Unwrap(changed, "run A") },
		"cut":         func() ([]byte, error) { return k.Unwrap(wrapped[:10], "run A") },
	} {
		if got, err := f(); !errors.Is(err, ErrDamaged) || got != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	for _, size := range []int{0, 16, 31, 33} {
		if _, err := OpenKey(make([]byte, size)); err == nil {
			t.Errorf("a key of %d bytes was taken", size)
		}
	}
}

func FuzzReader(f *testing.F) {
	sealed, key := written(f, chance(chunkSize+10))
	f.Add(sealed)
	f.Add(sealed[:20])
	f.Fuzz(func(t *testing.T, data []byte) {
		if got, err := opened(data, key); err == nil && !bytes.Equal(data, sealed) {
			t.Fatalf("%d bytes were made up", len(got))
		}
	})
}
