package run

import (
	"context"
	"net"
	"time"

	"golang.org/x/sys/unix"
)

// sshGoneLook is how often a program that waits for a signature is looked after.
const sshGoneLook = time.Second

// ListenSSHAgent serves the SSH agent socket at path for one user, in a pod. ask gives the reply to one message, or nil. It has
// no time limit: its context ends when the program that asked is gone, or with stop.
func ListenSSHAgent(path string, uid, gid int, log func(format string, a ...any), ask func(ctx context.Context, message []byte) []byte) (stop func(), err error) {
	ln, err := listenAccessSocket(path, uid, gid)
	if err != nil {
		return nil, err
	}
	s := &sshAgent{ln: ln, path: path, uid: uid, readWait: DefaultSSHAgentReadWait, done: make(chan struct{}), log: log}
	s.ctx, s.cancel = context.WithCancel(context.Background())
	places := make(chan struct{}, SSHAgentRequests)
	s.ask = func(conn *net.UnixConn, message []byte) []byte {
		select {
		case places <- struct{}{}:
			defer func() { <-places }()
		default:
			return nil
		}
		ctx, done := context.WithCancel(s.ctx)
		defer done()
		go func() {
			t := time.NewTicker(sshGoneLook)
			defer t.Stop()
			for {
				select {
				case <-ctx.Done():
					return
				case <-t.C:
					if gone(conn) {
						done()
						return
					}
				}
			}
		}()
		return ask(ctx, message)
	}
	go s.accept()
	return s.close, nil
}

// gone says whether the other end of a connection is closed. It takes no byte away.
func gone(conn *net.UnixConn) bool {
	raw, err := conn.SyscallConn()
	if err != nil {
		return true
	}
	over := false
	err = raw.Control(func(fd uintptr) {
		var b [1]byte
		n, _, err := unix.Recvfrom(int(fd), b[:], unix.MSG_PEEK|unix.MSG_DONTWAIT)
		over = err == nil && n == 0
	})
	return err != nil || over
}
