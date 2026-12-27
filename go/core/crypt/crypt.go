// Package crypt is all the encryption of the core's store: AES-256-GCM from the standard library, with keys
// that wrap keys.
//
//   - A content is encrypted in chunks with a key of its own, which is made by chance for this one writing. So
//     a nonce that counts the chunks is never used twice under one key, also when a writing breaks off, a
//     volume is put back or a copy lives on: the next writing has another key.
//   - A small secret, such as such a key, is wrapped with GCM and a nonce by chance (96 bits), and is bound to a
//     text that says what it is.
//
// The chunks are the STREAM construction of Hoang, Reyhanitabar, Rogaway and Vizár (2015), in the form of the
// age file format: the nonce is the number of the chunk and a last byte that is 1 for the last chunk alone. So a
// chunk that is changed, moved, taken out or cut off does not open.
package crypt

import (
	"bufio"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"errors"
	"io"
)

const (
	// KeySize is the size of every key, for AES-256.
	KeySize = 32
	// WrapOverhead is what [Key.Wrap] adds: a nonce and a tag.
	WrapOverhead = 12 + tagSize

	// chunkSize is the content of every chunk but the last.
	chunkSize = 64 << 10
	tagSize   = 16
	nonceSize = 12
)

// ErrDamaged: the bytes are not the ones that were written, or they were written as something else or with
// another key. Which one it is cannot be told.
var ErrDamaged = errors.New("crypt: the data is damaged, is of something else, or the key is another one")

// NewKey makes a key by chance.
func NewKey() []byte {
	key := make([]byte, KeySize)
	_, _ = rand.Read(key) // it gives no error: without chance the program ends
	return key
}

// Key wraps small secrets. One key wraps at most 2^32 of them, as SP 800-38D asks for nonces by chance; a run and
// an installation stay far below.
type Key struct{ aead cipher.AEAD }

// OpenKey takes the 32 bytes of a key.
func OpenKey(raw []byte) (Key, error) {
	if len(raw) != KeySize {
		return Key{}, errors.New("crypt: a key has 32 bytes")
	}
	block, err := aes.NewCipher(raw)
	if err != nil {
		return Key{}, err
	}
	aead, err := cipher.NewGCMWithRandomNonce(block)
	return Key{aead}, err
}

// Wrap encrypts a small secret. about says what it is and whose; only [Key.Unwrap] with the same text gives it
// back.
func (k Key) Wrap(secret []byte, about string) []byte {
	return k.aead.Seal(nil, nil, secret, []byte(about))
}

// Unwrap gives back what Wrap took, or ErrDamaged.
func (k Key) Unwrap(wrapped []byte, about string) ([]byte, error) {
	secret, err := k.aead.Open(nil, nil, wrapped, []byte(about))
	if err != nil {
		return nil, ErrDamaged
	}
	return secret, nil
}

func chunkCipher(key []byte) (cipher.AEAD, error) {
	if len(key) != KeySize {
		return nil, errors.New("crypt: a key has 32 bytes")
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(block)
}

// nonce counts the chunks. Its last byte is 1 for the last one.
type nonce [nonceSize]byte

func (n *nonce) next() {
	for i := nonceSize - 2; i >= 0; i-- {
		if n[i]++; n[i] != 0 {
			return
		}
	}
	panic("crypt: more than 2^88 chunks")
}

// Writer encrypts a content. Without Close the content is not whole, and no reader takes it.
type Writer struct {
	to     io.Writer
	aead   cipher.AEAD
	nonce  nonce
	buffer []byte
	err    error
}

// NewWriter makes a key and encrypts with it. The caller wraps the key and keeps it. That the key is made here
// is what keeps a nonce from being used twice: nobody can give one that was used.
func NewWriter(to io.Writer) (w *Writer, key []byte, err error) {
	key = NewKey()
	aead, err := chunkCipher(key)
	if err != nil {
		return nil, nil, err
	}
	return &Writer{to: to, aead: aead, buffer: make([]byte, 0, chunkSize+tagSize)}, key, nil
}

func (w *Writer) Write(data []byte) (int, error) {
	written := 0
	for len(data) > 0 {
		if w.err != nil {
			return written, w.err
		}
		// A full chunk goes out only when more follows, so that the last one is known.
		if len(w.buffer) == chunkSize {
			w.flush()
			continue
		}
		n := min(len(data), chunkSize-len(w.buffer))
		w.buffer = append(w.buffer, data[:n]...)
		data, written = data[n:], written+n
	}
	return written, w.err
}

func (w *Writer) flush() {
	sealed := w.aead.Seal(w.buffer[:0], w.nonce[:], w.buffer, nil)
	w.nonce.next()
	// After an error nothing more goes out: the number of the chunk is used.
	if _, err := w.to.Write(sealed); err != nil {
		w.err = err
	}
	w.buffer = w.buffer[:0]
}

var errClosed = errors.New("crypt: the content is closed")

// Close writes the last chunk. It does not close what is under it.
func (w *Writer) Close() error {
	if w.err != nil {
		return w.err
	}
	w.nonce[nonceSize-1] = 1
	w.flush()
	if w.err != nil {
		return w.err
	}
	w.err = errClosed
	return nil
}

// Reader decrypts what a [Writer] wrote. It gives no byte that was not checked. What it gave before an error
// is right and not whole: only io.EOF says that it was all.
type Reader struct {
	from  *bufio.Reader
	aead  cipher.AEAD
	nonce nonce
	chunk []byte
	rest  []byte
	err   error
}

// NewReader takes the key that [NewWriter] gave.
func NewReader(from io.Reader, key []byte) (*Reader, error) {
	aead, err := chunkCipher(key)
	if err != nil {
		return nil, err
	}
	return &Reader{from: bufio.NewReaderSize(from, chunkSize+tagSize+1), aead: aead, chunk: make([]byte, chunkSize+tagSize)}, nil
}

func (r *Reader) Read(into []byte) (int, error) {
	if len(into) == 0 {
		return 0, nil
	}
	for len(r.rest) == 0 {
		if r.err != nil {
			return 0, r.err
		}
		r.fill()
	}
	n := copy(into, r.rest)
	r.rest = r.rest[n:]
	return n, nil
}

// fill opens the next chunk. After an error, and after the last chunk, r.err is set.
func (r *Reader) fill() {
	n, err := io.ReadFull(r.from, r.chunk)
	last := false
	switch {
	case err == nil:
		_, ahead := r.from.Peek(1)
		if ahead != nil && ahead != io.EOF {
			r.err = ahead
			return
		}
		last = ahead == io.EOF
	case err == io.ErrUnexpectedEOF:
		last = true
	case err == io.EOF:
		// Even an empty content has a chunk.
		r.err = ErrDamaged
		return
	default:
		r.err = err
		return
	}
	if last {
		r.nonce[nonceSize-1] = 1
	}
	first := r.nonce == nonce{nonceSize - 1: r.nonce[nonceSize-1]}
	content, err := r.aead.Open(r.chunk[:0], r.nonce[:], r.chunk[:n], nil)
	if err != nil || last && len(content) == 0 && !first {
		r.err = ErrDamaged
		return
	}
	if r.rest = content; last {
		r.err = io.EOF
		return
	}
	r.nonce.next()
}

// Size is how many bytes a content of n bytes takes when it is encrypted.
func Size(n int64) int64 { return n + tagSize*max(1, (n+chunkSize-1)/chunkSize) }
