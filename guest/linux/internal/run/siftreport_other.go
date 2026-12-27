//go:build !linux

package run

import "net"

// siftCredentials does nothing off Linux: only the tests on a development machine run here.
func siftCredentials(*net.UnixConn) error { return nil }

// siftReadReal reads one datagram. Off Linux the kernel names no sender, so the uid is -1 and
// every datagram is dropped; tests replace siftRead.
func siftReadReal(conn *net.UnixConn, buf []byte) (int, int, error) {
	n, err := conn.Read(buf)
	return n, -1, err
}

// siftRead is siftReadReal; tests replace it.
var siftRead = siftReadReal
