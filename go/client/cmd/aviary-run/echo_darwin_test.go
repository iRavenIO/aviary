package main

import (
	"bytes"
	"os"
	"strings"
	"syscall"
	"testing"
	"unsafe"
)

// terminal opens a pseudo terminal: what a person types goes into master.
func terminal(t *testing.T) (master, line *os.File) {
	t.Helper()
	master, err := os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		t.Skip("no pseudo terminal here:", err)
	}
	t.Cleanup(func() { _ = master.Close() })
	var name [128]byte
	for _, do := range []struct {
		request uintptr
		at      unsafe.Pointer
	}{{syscall.TIOCPTYGRANT, nil}, {syscall.TIOCPTYUNLK, nil}, {syscall.TIOCPTYGNAME, unsafe.Pointer(&name)}} {
		if _, _, no := syscall.Syscall(syscall.SYS_IOCTL, master.Fd(), do.request, uintptr(do.at)); no != 0 {
			t.Fatal(no)
		}
	}
	line, err = os.OpenFile(string(name[:bytes.IndexByte(name[:], 0)]), os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = line.Close() })
	return master, line
}

func modes(t *testing.T, f *os.File) (m syscall.Termios) {
	t.Helper()
	if _, _, no := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), syscall.TIOCGETA, uintptr(unsafe.Pointer(&m))); no != 0 {
		t.Fatal(no)
	}
	return m
}

func TestTheEchoOfARealTerminal(t *testing.T) {
	master, line := terminal(t)
	before := modes(t, line)
	restore, is, err := hide(line)
	if err != nil || !is {
		t.Fatal(is, err)
	}
	if now := modes(t, line); now.Lflag&(syscall.ECHO|syscall.ICANON) != 0 || now.Lflag&syscall.ISIG == 0 {
		t.Fatalf("%#x", now.Lflag) // the long line would never arrive
	}
	// Longer than a terminal collects in one line by itself.
	long := strings.Repeat("v", 5000)
	go func() { _, _ = master.WriteString(long + "\r") }()
	value, err := typed(line)
	if err != nil || string(value) != long {
		t.Error(len(value), err)
	}
	restore()
	if after := modes(t, line); after.Lflag&^syscall.PENDIN != before.Lflag&^syscall.PENDIN || after.Cc != before.Cc {
		t.Errorf("%#x %#x", before.Lflag, after.Lflag)
	}
	// Nothing came back to the screen while the echo was off.
	if _, err := line.WriteString("end"); err != nil {
		t.Fatal(err)
	}
	var seen [64]byte
	n, err := master.Read(seen[:])
	if err != nil || strings.Contains(string(seen[:n]), "v") {
		t.Errorf("%q %v", seen[:n], err)
	}
}
