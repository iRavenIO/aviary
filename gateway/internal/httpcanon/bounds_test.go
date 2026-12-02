package httpcanon

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"net/http"
	"runtime"
	"strings"
	"sync"
	"testing"
	"testing/iotest"
	"time"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/hpack"
)

// The worst case of buffered HTTP/2 upload data, across every connection
// the netstack allows, stays within 32 MiB, half the netstack's own
// MaxBufferBytes (review B1-1).
func TestH2UploadBudget(t *testing.T) {
	if H2UploadBudgetBytes != H2MaxConnections*H2MaxUploadBufferPerConnection {
		t.Fatalf("budget %d is not connections times window", H2UploadBudgetBytes)
	}
	if H2UploadBudgetBytes > 32<<20 {
		t.Fatalf("worst case %d bytes of HTTP/2 upload data", H2UploadBudgetBytes)
	}
	if H2MaxUploadBufferPerStream > H2MaxUploadBufferPerConnection {
		t.Fatal("stream window above connection window")
	}
}

// h2Event is what a raw client read from the server, copied out of the
// framer's buffer.
type h2Event struct {
	settings map[http2.SettingID]uint32
	window   uint32 // connection WINDOW_UPDATE increment
	refused  bool   // RST_STREAM or GOAWAY
	code     http2.ErrCode
}

// A guest that sends more upload data than the connection window, while
// the handler reads none of it, is stopped by flow control: the server
// ends the connection instead of buffering more (review B1-1).
func TestH2FlowControlHoldsGuest(t *testing.T) {
	srv, cli := net.Pipe()
	release := make(chan struct{})
	handler := http.HandlerFunc(func(http.ResponseWriter, *http.Request) { <-release })
	served := make(chan struct{})
	go func() {
		ServeHTTP2(srv, handler)
		close(served)
	}()
	t.Cleanup(func() {
		close(release)
		_ = cli.Close()
		_ = srv.Close()
		select {
		case <-served:
		case <-time.After(5 * time.Second):
			t.Error("server did not stop")
		}
	})

	fr := http2.NewFramer(cli, cli)
	var mu sync.Mutex
	events := make(chan h2Event, 256)
	go func() {
		defer close(events)
		for {
			f, err := fr.ReadFrame()
			if err != nil {
				return
			}
			switch f := f.(type) {
			case *http2.SettingsFrame:
				if f.IsAck() {
					continue
				}
				m := map[http2.SettingID]uint32{}
				_ = f.ForeachSetting(func(s http2.Setting) error {
					m[s.ID] = s.Val
					return nil
				})
				mu.Lock()
				_ = fr.WriteSettingsAck()
				mu.Unlock()
				events <- h2Event{settings: m}
			case *http2.WindowUpdateFrame:
				if f.StreamID == 0 {
					events <- h2Event{window: f.Increment}
				}
			case *http2.RSTStreamFrame:
				events <- h2Event{refused: true, code: f.ErrCode}
			case *http2.GoAwayFrame:
				events <- h2Event{refused: true, code: f.ErrCode}
			}
		}
	}()

	write := func(f func() error) {
		mu.Lock()
		defer mu.Unlock()
		_ = f() // the server may close the pipe once the window is spent
	}
	write(func() error {
		if _, err := io.WriteString(cli, http2.ClientPreface); err != nil {
			return err
		}
		return fr.WriteSettings()
	})

	// The server's SETTINGS give the stream window.
	var streamWindow uint32
	select {
	case e := <-events:
		if e.settings == nil {
			t.Fatal("first frame is not SETTINGS")
		}
		v, ok := e.settings[http2.SettingInitialWindowSize]
		if !ok || v != H2MaxUploadBufferPerStream {
			t.Fatalf("stream window %d, want %d", v, H2MaxUploadBufferPerStream)
		}
		streamWindow = v
	case <-time.After(5 * time.Second):
		t.Fatal("no SETTINGS")
	}

	// Fill the connection window, one stream window at a time, then send
	// one byte more on a new stream.
	var block bytes.Buffer
	enc := hpack.NewEncoder(&block)
	for _, f := range [][2]string{{":method", "POST"}, {":scheme", "https"}, {":authority", "api.example.com"}, {":path", "/up"}} {
		_ = enc.WriteField(hpack.HeaderField{Name: f[0], Value: f[1]})
	}
	headers := block.Bytes()
	open := func(id uint32) {
		write(func() error {
			return fr.WriteHeaders(http2.HeadersFrameParam{StreamID: id, BlockFragment: headers, EndHeaders: true})
		})
	}
	send := func(id uint32, n int) {
		for n > 0 {
			part := min(n, H2MaxFrameBytes)
			write(func() error { return fr.WriteData(id, false, make([]byte, part)) })
			n -= part
		}
	}
	left := H2MaxUploadBufferPerConnection
	id := uint32(1)
	for left > 0 {
		n := min(left, int(streamWindow))
		open(id)
		send(id, n)
		left -= n
		id += 2
	}
	open(id)
	send(id, 1)

	// Until the server refuses, it grants no window beyond its first
	// connection window: the handler reads nothing, so nothing is freed.
	granted := uint32(65535) // the protocol's initial connection window
	deadline := time.After(5 * time.Second)
	for {
		select {
		case e, ok := <-events:
			if !ok {
				t.Fatal("connection closed with no flow control error")
			}
			granted += e.window
			if granted > H2MaxUploadBufferPerConnection {
				t.Fatalf("connection window %d above %d", granted, H2MaxUploadBufferPerConnection)
			}
			if e.refused {
				if e.code != http2.ErrCodeFlowControl {
					t.Fatalf("refused with %v, want FLOW_CONTROL_ERROR", e.code)
				}
				return
			}
		case <-deadline:
			t.Fatal("server took data beyond the connection window")
		}
	}
}

// The HTTP/2 server has idle, header and PING timeouts (review B1-10).
func TestH2Timeouts(t *testing.T) {
	a, b := net.Pipe()
	defer func() { _ = a.Close(); _ = b.Close() }()
	s := newHTTP2Server(http.NotFoundHandler(), a)
	if s.IdleTimeout != H2IdleTimeout || H2IdleTimeout <= 0 {
		t.Fatalf("idle timeout %v", s.IdleTimeout)
	}
	if s.ReadHeaderTimeout != H2ReadHeaderTimeout || H2ReadHeaderTimeout <= 0 {
		t.Fatalf("read header timeout %v", s.ReadHeaderTimeout)
	}
	if s.HTTP2.SendPingTimeout != H2ReadIdleTimeout || H2ReadIdleTimeout <= 0 {
		t.Fatalf("read idle timeout %v", s.HTTP2.SendPingTimeout)
	}
	if s.HTTP2.PingTimeout != H2PingTimeout || H2PingTimeout <= 0 {
		t.Fatalf("ping timeout %v", s.HTTP2.PingTimeout)
	}
}

// A frame header that announces the largest payload and then stops costs
// one read step, not the announced size (review B1-2).
func TestFrameHeaderAloneIsCheap(t *testing.T) {
	hdr := []byte{0x82, 0x80 | 127}
	hdr = binary.BigEndian.AppendUint64(hdr, WebSocketMaxFramePayload)
	hdr = append(hdr, 1, 2, 3, 4) // mask key
	const runs = 20
	var before, after runtime.MemStats
	runtime.GC()
	runtime.ReadMemStats(&before)
	for range runs {
		_, err := ReadFrame(bytes.NewReader(hdr), true, WebSocketMaxFramePayload)
		wantReason(t, err, ReasonTruncated)
	}
	runtime.ReadMemStats(&after)
	per := (after.TotalAlloc - before.TotalAlloc) / runs
	if per > 4*WebSocketReadChunkBytes {
		t.Fatalf("%d bytes taken per header that announced %d", per, WebSocketMaxFramePayload)
	}
}

// A payload that arrives one byte at a time, over many read steps, is read
// whole and unmasked.
func TestFramePayloadInSteps(t *testing.T) {
	payload := bytes.Repeat([]byte("0123456789abcdef"), 3*WebSocketReadChunkBytes/16+3)
	f := &Frame{Fin: true, Opcode: OpBinary, Masked: true, MaskKey: [4]byte{9, 8, 7, 6}, Payload: payload}
	got, err := ReadFrame(iotest.OneByteReader(bytes.NewReader(frameBytes(t, f))), true, WebSocketMaxFramePayload)
	if err != nil || !bytes.Equal(got.Payload, payload) {
		t.Fatalf("%v", err)
	}
	// Cut one byte short.
	b := frameBytes(t, f)
	_, err = ReadFrame(bytes.NewReader(b[:len(b)-1]), true, WebSocketMaxFramePayload)
	wantReason(t, err, ReasonTruncated)
}

// A declared body with no bytes at all (an HTTP/2 stream with
// content-length and END_STREAM but no DATA) is refused before the head is
// written, so the next hop never waits for a body (review B1-8).
func TestWriteDeclaredBodyMissing(t *testing.T) {
	for name, body := range map[string]io.Reader{
		"nil":   nil,
		"empty": strings.NewReader(""),
		"eof":   eofReader{},
	} {
		t.Run(name, func(t *testing.T) {
			r := &Request{
				Proto: "HTTP/2.0", Method: "POST", Scheme: "https", Host: "api.example.com", Port: 443,
				Target: "/v1/messages", Header: Header{}, Body: body,
				ContentLength: 5, BodyDeclared: true,
			}
			var out bytes.Buffer
			err := WriteRequest(&out, r)
			wantReason(t, err, ReasonTruncated)
			if out.Len() != 0 {
				t.Fatalf("wrote %q before refusing", out.String())
			}
		})
	}
}

// A body longer than one read step still goes out whole after its head.
func TestWriteBodyAfterFirstBytes(t *testing.T) {
	body := bytes.Repeat([]byte("z"), StreamBufferBytes+7)
	r := &Request{
		Proto: "HTTP/1.1", Method: "PUT", Scheme: "https", Host: "api.example.com", Port: 443,
		Target: "/f", Header: Header{}, Body: iotest.HalfReader(bytes.NewReader(body)),
		ContentLength: int64(len(body)), BodyDeclared: true,
	}
	var out bytes.Buffer
	if err := WriteRequest(&out, r); err != nil {
		t.Fatal(err)
	}
	head, rest, ok := strings.Cut(out.String(), "\r\n\r\n")
	if !ok || !strings.Contains(head, "content-length: 32775") || rest != string(body) {
		t.Fatalf("head %q, body %d bytes", head, len(rest))
	}
}
