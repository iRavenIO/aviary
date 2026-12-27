//go:build linux

package run

import (
	"net"

	"golang.org/x/sys/unix"
)

// siftCredentials asks the kernel to attach the sender's credentials to every datagram of
// conn (SO_PASSCRED), so siftRead knows who sent it whatever the socket's mode allows.
func siftCredentials(conn *net.UnixConn) error {
	raw, err := conn.SyscallConn()
	if err != nil {
		return err
	}
	var serr error
	if err := raw.Control(func(fd uintptr) {
		serr = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_PASSCRED, 1)
	}); err != nil {
		return err
	}
	return serr
}

// siftReadReal reads one datagram and the uid the kernel names as its sender; -1 when the
// datagram carries no credentials or was cut (MSG_TRUNC: longer than buf).
func siftReadReal(conn *net.UnixConn, buf []byte) (int, int, error) {
	oob := make([]byte, unix.CmsgSpace(unix.SizeofUcred))
	n, oobn, flags, _, err := conn.ReadMsgUnix(buf, oob)
	if err != nil {
		return 0, -1, err
	}
	if flags&unix.MSG_TRUNC != 0 {
		return len(buf), -1, nil
	}
	msgs, err := unix.ParseSocketControlMessage(oob[:oobn])
	if err != nil {
		return n, -1, nil
	}
	for i := range msgs {
		cred, err := unix.ParseUnixCredentials(&msgs[i])
		if err == nil {
			return n, int(cred.Uid), nil
		}
	}
	return n, -1, nil
}

// siftRead is siftReadReal; tests replace it.
var siftRead = siftReadReal
