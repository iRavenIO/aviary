package link

import (
	"bytes"
	"encoding/binary"
	"errors"
	"testing"
	"time"
)

// FuzzFrame gives the frame reader any bytes. What it takes must be the one way to write that frame.
func FuzzFrame(f *testing.F) {
	f.Add(hello{lane: Frames, attempt: 1, guest: linkID{1}, keeper: linkID{2}}.encode())
	f.Add(numbered(1, typeOpen, 1, []byte("\x02files")))
	f.Add(numbered(2, typeData, 1, []byte("data")))
	f.Add(numbered(3, typeWindow, 1, number(1<<20)))
	f.Add(numbered(4, typeReset, 1, u32(7)))
	f.Add(numbered(5, typeFin, 1, nil))
	f.Add(numbered(6, typeStreams, 0, number(128)))
	f.Add(frame{kind: typeAck, position: 9}.encode())
	f.Add(byeFrame(EndFault))
	f.Add([]byte{8, 0, 0xff, 0xff, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1})
	f.Fuzz(func(t *testing.T, b []byte) {
		var buf [headerSize + MaxData]byte
		r := bytes.NewReader(b)
		got, err := readFrame(r, &buf)
		read := len(b) - r.Len()
		var fault *FaultError
		if errors.As(err, &fault) && read != headerSize {
			t.Fatalf("a refused frame was read for %d bytes", read)
		}
		if err != nil {
			return
		}
		if !bytes.Equal(got.encode(), b[:read]) {
			t.Fatal("the frame has another form")
		}
		if h, err := asHello(got); err == nil && !bytes.Equal(h.encode(), b[:read]) {
			t.Fatal("the hello has another form")
		}
	})
}

// FuzzPeer lets the input play the peer of a lane with two streams, and holds the lane to its limits.
// Each step is a type, a stream and a number.
func FuzzPeer(f *testing.F) {
	f.Add([]byte{7, 1, 0, 8, 1, 200, 10, 1, 0, 11, 2, 0, 9, 2, 50, 6, 0, 9, 3, 0, 1})
	f.Add([]byte{7, 1, 0, 8, 1, 255, 8, 1, 255, 8, 1, 255}) // past the window
	f.Add([]byte{7, 1, 0, 7, 3, 0, 7, 5, 0, 7, 7, 0})       // past the streams
	id := newTestIdentity(f)
	peer := newTestIdentity(f)
	f.Fuzz(func(t *testing.T, b []byte) {
		const window, streams = 1 << 10, 2
		l, err := newLink(Config{Identity: id.cert, Peer: peer.pin, Clock: newFakeClock(), Window: window, Streams: streams}, false)
		if err != nil {
			t.Fatal(err)
		}
		la := l.lanes[Main]
		c := &conn{link: l, lane: la, wake: make(chan struct{}, 1)}
		la.conn = c
		l.mu.Lock()
		defer l.mu.Unlock()
		la.credit = 1
		la.opened = 1
		own := newStream(la, Bulk, "own", true)
		own.out = make([]byte, window)
		la.ready(own)
		for ; len(b) >= 3; b = b[3:] {
			for range 4 {
				la.next(time.Time{})
			}
			fr := frame{kind: frameType(b[0] % 12), stream: uint32(b[1] % 8)}
			n := uint64(b[2])
			switch fr.kind {
			case typeAck:
				fr.position = la.acked + n%4
			case typeStreams, typeWindow:
				fr.payload = binary.BigEndian.AppendUint64(nil, n*8)
			case typeOpen:
				fr.payload = []byte{byte(n % 4)}
			case typeData:
				fr.payload = make([]byte, 1+n*4)
			case typeReset:
				fr.payload = u32(uint32(n))
			case typeHello, typeBye, 0:
				continue
			}
			if fr.numbered() {
				fr.position = la.got + 1
			}
			err := c.take(fr)
			held := 0
			for s := range la.all {
				held += len(s.in)
				if len(s.in) > window {
					t.Fatalf("a stream holds %d bytes", len(s.in))
				}
			}
			if len(la.all) > streams+1 || len(la.accept) > streams || held > window*(streams+1) {
				t.Fatalf("%d streams with %d bytes", len(la.all), held)
			}
			if err != nil {
				return
			}
		}
	})
}
