package proxy

import (
	"bytes"
	"encoding/binary"
	"errors"
	"net"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// The clear-text start of an SSH server's side.
//
// Up to NEWKEYS an SSH connection is not encrypted (RFC 4253). av-proxy reads
// the server's host key and its signature over the exchange hash from the key
// exchange reply of the first exchange, without changing a byte. Everything it
// cannot read ends the reading: the stream goes on, and no session is
// reported.

const (
	// sshTapTotal bounds every byte read before the reply.
	sshTapTotal = 128 << 10
	// sshTapLine bounds one line before and of the identification string.
	sshTapLine = 8 << 10
	// sshTapPacket bounds packet_length (RFC 4253, 6.1).
	sshTapPacket = 35000

	msgIgnore  = 2
	msgDebug   = 4
	msgKexInit = 20
	// msgKexReply is the reply of (EC)DH and hybrid exchanges, and the group
	// of a group exchange.
	msgKexReply    = 31
	msgKexGexReply = 33
)

var errNotWritten = errors.New("proxy: connection cannot close its write side")

// sshKex parses the server's bytes. It holds at most one line or packet.
type sshKex struct {
	buf    []byte
	total  int
	banner bool
	done   bool
}

// feed takes the next bytes of the server. It returns the host key and the
// signature in the call that completes the key exchange reply, once.
func (k *sshKex) feed(p []byte) (hostKey, signature []byte) {
	for len(p) > 0 && !k.done {
		// One byte more than the bound is never kept.
		n := min(len(p), sshTapTotal-k.total)
		if n == 0 {
			k.stop()
			break
		}
		// Chunked, so that the buffer stays near one packet.
		n = min(n, 4<<10)
		k.total += n
		k.buf = append(k.buf, p[:n]...)
		p = p[n:]
		if hostKey, signature = k.parse(); hostKey != nil {
			return hostKey, signature
		}
	}
	return nil, nil
}

func (k *sshKex) stop() {
	k.done = true
	k.buf = nil
}

func (k *sshKex) parse() ([]byte, []byte) {
	off := 0
	for !k.done {
		rest := k.buf[off:]
		if !k.banner {
			end := bytes.IndexByte(rest, '\n')
			if end < 0 {
				if len(rest) > sshTapLine {
					k.stop()
				}
				break
			}
			if end > sshTapLine {
				k.stop()
				break
			}
			line := rest[:end]
			off += end + 1
			if bytes.HasPrefix(line, []byte("SSH-")) {
				if !bytes.HasPrefix(line, []byte("SSH-2.0-")) && !bytes.HasPrefix(line, []byte("SSH-1.99-")) {
					k.stop()
					break
				}
				k.banner = true
			}
			continue
		}
		if len(rest) < 4 {
			break
		}
		length := int(binary.BigEndian.Uint32(rest))
		if length < 2 || length > sshTapPacket {
			k.stop()
			break
		}
		if len(rest) < 4+length {
			break
		}
		padding := int(rest[4])
		if padding < 4 || padding > length-2 {
			k.stop()
			break
		}
		payload := rest[5 : 4+length-padding]
		off += 4 + length
		switch payload[0] {
		case msgIgnore, msgDebug, msgKexInit:
		case msgKexReply, msgKexGexReply:
			fields, ok := sshStrings(payload[1:], 3)
			// Message 31 with two values is the group of a group exchange.
			if payload[0] == msgKexReply && ok && len(fields) == 2 {
				continue
			}
			if !ok || len(fields) != 3 ||
				len(fields[0]) == 0 || len(fields[0]) > wire.MaxSSHHostKeyBytes ||
				len(fields[2]) == 0 || len(fields[2]) > wire.MaxSSHSignatureBytes {
				k.stop()
				break
			}
			hostKey, signature := bytes.Clone(fields[0]), bytes.Clone(fields[2])
			k.stop()
			return hostKey, signature
		default:
			k.stop()
		}
	}
	if !k.done {
		k.buf = append(k.buf[:0], k.buf[off:]...)
	}
	return nil, nil
}

// sshStrings splits b into at most limit SSH strings, with nothing left over.
func sshStrings(b []byte, limit int) ([][]byte, bool) {
	var out [][]byte
	for len(b) > 0 {
		if len(out) == limit || len(b) < 4 {
			return nil, false
		}
		n := binary.BigEndian.Uint32(b)
		if uint64(n) > uint64(len(b)-4) {
			return nil, false
		}
		out = append(out, b[4:4+int(n)])
		b = b[4+int(n):]
	}
	return out, true
}

// sshTap is the connection to av-injector of an SSH stream. found runs before
// Read returns the bytes that hold the reply.
type sshTap struct {
	net.Conn
	kex   sshKex
	found func(hostKey, signature []byte)
}

func (t *sshTap) Read(p []byte) (int, error) {
	n, err := t.Conn.Read(p)
	if n > 0 {
		if hostKey, signature := t.kex.feed(p[:n]); hostKey != nil {
			t.found(hostKey, signature)
		}
	}
	return n, err
}

// CloseWrite half-closes like the connection below, which Relay needs.
func (t *sshTap) CloseWrite() error {
	if cw, ok := t.Conn.(interface{ CloseWrite() error }); ok {
		return cw.CloseWrite()
	}
	return errNotWritten
}
