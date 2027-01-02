package run

import (
	"bytes"
	"context"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestASocketForSignaturesInAPod(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "av-sign-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	path := filepath.Join(dir, "a", "s.sock")
	asked, left := make(chan []byte, 8), make(chan struct{}, 8)
	stop, err := ListenSSHAgent(path, os.Getuid(), os.Getgid(), t.Logf, func(ctx context.Context, message []byte) []byte {
		asked <- message
		if len(message) == 1 {
			return []byte{sshAgentIdentitiesAnswer, 0, 0, 0, 0}
		}
		<-ctx.Done()
		left <- struct{}{}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	open := func() *net.UnixConn {
		t.Helper()
		c, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: path, Net: "unix"})
		if err != nil {
			t.Fatal(err)
		}
		_ = c.SetDeadline(time.Now().Add(20 * time.Second))
		return c
	}
	read := func(c net.Conn, n int) []byte {
		t.Helper()
		b := make([]byte, n)
		if _, err := c.Read(b); err != nil {
			t.Fatal(err)
		}
		return b
	}
	c := open()
	_, _ = c.Write([]byte{0, 0, 0, 1, 99}) // a message that no agent of ours knows
	if got := read(c, 5); !bytes.Equal(got, []byte{0, 0, 0, 1, sshAgentFailure}) || len(asked) != 0 {
		t.Errorf("another message got %v", got)
	}
	_, _ = c.Write([]byte{0, 0, 0, 1, sshAgentRequestIdentities})
	if got := read(c, 9); got[4] != sshAgentIdentitiesAnswer {
		t.Errorf("a list got %v", got)
	}
	<-asked
	// The program that waits for a signature is ended. Nobody waits for it after that.
	_, _ = c.Write([]byte{0, 0, 0, 2, sshAgentSignRequest, 0})
	<-asked
	_ = c.Close()
	select {
	case <-left:
	case <-time.After(20 * time.Second):
		t.Fatal("the question goes on without the one who asked")
	}
	// The end of the run ends one that still waits.
	c = open()
	_, _ = c.Write([]byte{0, 0, 0, 2, sshAgentSignRequest, 0})
	<-asked
	stop()
	if len(left) != 1 {
		t.Error("the end left a question open")
	}
	if _, err := os.Lstat(path); err == nil {
		t.Error("the socket is still there")
	}
}
