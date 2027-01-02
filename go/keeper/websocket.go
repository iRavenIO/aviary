package keeper

import (
	"bufio"
	"crypto/sha1" //nolint:gosec // RFC 6455 has it to tell a WebSocket from other answers, and not for secrecy
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/run"
)

// The server's side of RFC 6455, as far as api/run/v1/streams.md needs it: binary messages of at most 64 KiB, no
// extension, one subprotocol.

const (
	subprotocol = "aviary.stream.v1alpha1"
	maxMessage  = 64 << 10

	wsMore, wsText, wsBinary, wsClose, wsPing, wsPong = 0, 1, 2, 8, 9, 10

	closeNormal, closeProtocol, closeAgain = 1000, 1008, 1013

	// takeWait is how long a client may take nothing of what is on its way.
	takeWait = time.Minute
)

// errFrame: the client broke the text of the streams.
var errFrame = errors.New("keeper: a frame that has no place here")

type socket struct {
	conn net.Conn
	in   *bufio.Reader
}

// words says whether one of the comma separated words of a header is word.
func words(h http.Header, name, word string, fold bool) bool {
	return slices.ContainsFunc(h.Values(name), func(v string) bool {
		return slices.ContainsFunc(strings.Split(v, ","), func(p string) bool {
			p = strings.TrimSpace(p)
			return p == word || fold && strings.EqualFold(p, word)
		})
	})
}

// opening checks the request for a stream and gives the key of the answer.
func opening(r *http.Request, protocol string) (string, error) {
	key := r.Header.Get("Sec-WebSocket-Key")
	b, err := base64.StdEncoding.DecodeString(key)
	if err != nil || len(b) != 16 || !words(r.Header, "Connection", "upgrade", true) || !words(r.Header, "Upgrade", "websocket", true) ||
		r.Header.Get("Sec-WebSocket-Version") != "13" || !words(r.Header, "Sec-WebSocket-Protocol", protocol, false) {
		return "", &run.Error{Code: run.InvalidRequest, Message: "This call is a WebSocket with the subprotocol " + protocol + "."}
	}
	sum := sha1.Sum([]byte(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")) //nolint:gosec // see the import
	return base64.StdEncoding.EncodeToString(sum[:]), nil
}

// upgrade makes a stream of the connection. accept comes from opening.
func upgrade(w http.ResponseWriter, accept, protocol string) (*socket, error) {
	conn, both, err := http.NewResponseController(w).Hijack()
	if err != nil {
		return nil, err
	}
	_ = conn.SetDeadline(time.Time{})
	s := &socket{conn: conn, in: both.Reader}
	_ = conn.SetWriteDeadline(time.Now().Add(takeWait))
	_, err = io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "+
		accept+"\r\nSec-WebSocket-Protocol: "+protocol+"\r\nAviary-Request-Id: "+w.Header().Get("aviary-request-id")+"\r\n\r\n")
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	return s, nil
}

// write sends one frame. Only one goroutine may use it.
func (s *socket) write(kind byte, b []byte) error {
	head := []byte{0x80 | kind, 0}
	switch n := len(b); {
	case n < 126:
		head[1] = byte(n)
	case n <= 0xffff:
		head[1] = 126
		head = binary.BigEndian.AppendUint16(head, uint16(n))
	default:
		head[1] = 127
		head = binary.BigEndian.AppendUint64(head, uint64(n))
	}
	if err := s.conn.SetWriteDeadline(time.Now().Add(takeWait)); err != nil {
		return err
	}
	_, err := s.conn.Write(append(head, b...))
	return err
}

func (s *socket) close(code int, why string) {
	_ = s.write(wsClose, append(binary.BigEndian.AppendUint16(nil, uint16(code)), why...)) //nolint:gosec // one of the three above
}

// read gives the next whole binary message, or a ping, pong or close.
func (s *socket) read() (kind byte, b []byte, err error) {
	begun := false
	for {
		fin, op, part, err := s.frame(maxMessage - len(b))
		switch {
		case err != nil:
			return 0, nil, err
		case op >= wsClose:
			if begun {
				// It may stand between the parts of a message, and then it can wait: a close ends the message anyway.
				if op == wsClose {
					return op, part, nil
				}
				continue
			}
			return op, part, nil
		case op == wsBinary && !begun, op == wsMore && begun:
			begun, b = true, append(b, part...)
			if fin {
				return wsBinary, b, nil
			}
		default:
			return 0, nil, errFrame
		}
	}
}

func (s *socket) frame(most int) (fin bool, op byte, b []byte, err error) {
	var head [2]byte
	if _, err = io.ReadFull(s.in, head[:]); err != nil {
		return false, 0, nil, err
	}
	fin, op = head[0]&0x80 != 0, head[0]&0x0f
	n := uint64(head[1] & 0x7f)
	control := op >= wsClose
	// No extension was agreed on, every frame of a client is masked, and a control frame is short and whole.
	if head[0]&0x70 != 0 || head[1]&0x80 == 0 || op > wsBinary && op < wsClose || op > wsPong || control && (!fin || n > 125) {
		return false, 0, nil, errFrame
	}
	more := make([]byte, 0, 8)
	switch n {
	case 126:
		more = more[:2]
	case 127:
		more = more[:8]
	}
	if _, err = io.ReadFull(s.in, more); err != nil {
		return false, 0, nil, err
	}
	if len(more) > 0 {
		n = 0
		for _, c := range more {
			n = n<<8 | uint64(c)
		}
	}
	if !control && n > uint64(max(most, 0)) {
		return false, 0, nil, errFrame
	}
	var mask [4]byte
	if _, err = io.ReadFull(s.in, mask[:]); err != nil {
		return false, 0, nil, err
	}
	b = make([]byte, n)
	if _, err = io.ReadFull(s.in, b); err != nil {
		return false, 0, nil, err
	}
	for i := range b {
		b[i] ^= mask[i%4]
	}
	return fin, op, b, nil
}
