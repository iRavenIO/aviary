// Command sandbox-probe tries one act and reports whether the sandbox it runs
// under allowed it. The tests in tests/security/sandbox-*.sh run it under each
// helper profile with sandbox-exec (plan task 11, requirement S-9).
//
// Usage: sandbox-probe <act> [argument]
//
//	start              do nothing; proves a Go binary starts under the profile
//	read <path>        open the path and read one byte (a folder is listed)
//	write <path>       create the path, which must not exist, and write to it
//	exec <path>        start the program at path with no arguments
//	listen             open a TCP listening socket on 127.0.0.1, any port
//	connect <addr>     open a TCP connection to host:port
//	socketpair         make a Unix stream socket pair
//	inet               make an IPv4 TCP socket, without connecting it
//	resolve <name>     look the name up with the system resolver
//	ifaddrs            list the Mac's interface addresses
//	verify             check a fresh self-signed certificate against the
//	                   system roots; allowed means the platform verifier
//	                   answered "unknown authority", as it does unsandboxed
//
// Exit status: 0 the act was allowed, 10 the act was refused with EPERM or
// EACCES (what a sandbox denial returns), 11 any other failure, 2 bad usage.
// One line on standard output says which.
//
// The probe also has one mode that runs outside the sandbox, as the test's
// stand-in for aviaryd:
//
//	launch <kinds> <command> [arguments]
//
// It starts the command with one inherited descriptor per comma-separated
// kind, numbered from 3: "dgram" or "stream" (one end of a Unix socket pair)
// "pipe" (the read end of a pipe) or "records" (the write end of a pipe the
// probe reads and drops). The probe keeps the other ends open, so
// the command waits on them. After a settle time it checks that the command
// is still running, sends SIGTERM and returns the command's exit status. It
// exits 12 when the command ended before the signal or was killed by one.
//
//	serve <seconds>
//
// It listens on 127.0.0.1 on a free port, prints "port <n>" on one line,
// accepts and closes connections, and exits after the given seconds. It is
// the loopback listener the tests connect to; nothing leaves the Mac.
package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"
)

const (
	exitAllowed = 0
	exitUsage   = 2
	exitDenied  = 10
	exitOther   = 11
)

func main() {
	if len(os.Args) < 2 {
		fmt.Println("usage: sandbox-probe <act> [argument]")
		os.Exit(exitUsage)
	}
	act, arg := os.Args[1], ""
	if act == "launch" {
		os.Exit(launch(os.Args[2:]))
	}
	if act == "serve" {
		os.Exit(serve(os.Args[2:]))
	}
	if len(os.Args) > 2 {
		arg = os.Args[2]
	}
	err, ok := try(act, arg)
	if !ok {
		fmt.Println("usage: unknown act or missing argument:", act)
		os.Exit(exitUsage)
	}
	os.Exit(report(act, err))
}

// report prints the outcome of the act and returns the exit status.
func report(act string, err error) int {
	switch {
	case err == nil:
		fmt.Println(act + ": allowed")
		return exitAllowed
	case errors.Is(err, syscall.EPERM) || errors.Is(err, syscall.EACCES):
		fmt.Println(act+": denied:", err)
		return exitDenied
	default:
		fmt.Println(act+": failed:", err)
		return exitOther
	}
}

// try runs the act. ok is false when the act is unknown or needs an
// argument it did not get.
func try(act, arg string) (err error, ok bool) {
	needArg := map[string]bool{"read": true, "write": true, "exec": true, "connect": true, "resolve": true}
	if needArg[act] && arg == "" {
		return nil, false
	}
	switch act {
	case "start":
		return nil, true
	case "read":
		return read(arg), true
	case "write":
		return write(arg), true
	case "exec":
		// The probe's own standard streams, so the act needs no /dev/null.
		cmd := exec.Command(arg, "-c", "exit 0")
		cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
		return cmd.Run(), true
	case "listen":
		l, err := net.Listen("tcp", "127.0.0.1:0")
		if err == nil {
			_ = l.Close()
		}
		return err, true
	case "connect":
		c, err := net.DialTimeout("tcp", arg, 5*time.Second)
		if err == nil {
			_ = c.Close()
		}
		return err, true
	case "socketpair":
		fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
		if err == nil {
			_ = syscall.Close(fds[0])
			_ = syscall.Close(fds[1])
		}
		return err, true
	case "inet":
		fd, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_STREAM, 0)
		if err == nil {
			_ = syscall.Close(fd)
		}
		return err, true
	case "resolve":
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, err := net.DefaultResolver.LookupNetIP(ctx, "ip4", arg)
		return err, true
	case "passfd":
		return passFD(), true
	case "ifaddrs":
		_, err := net.InterfaceAddrs()
		return err, true
	case "verify":
		return verify(), true
	}
	return nil, false
}

// passFD does what the hand-off between av-netstack, av-proxy and
// av-injector does: make a stream socket pair, send one end over a second
// pair with SCM_RIGHTS, receive it and write through it.
func passFD() error {
	carrier, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return err
	}
	defer func() { _ = syscall.Close(carrier[0]); _ = syscall.Close(carrier[1]) }()
	stream, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return err
	}
	defer func() { _ = syscall.Close(stream[0]); _ = syscall.Close(stream[1]) }()
	if err := syscall.Sendmsg(carrier[0], []byte{1}, syscall.UnixRights(stream[1]), nil, 0); err != nil {
		return err
	}
	oob := make([]byte, syscall.CmsgSpace(4))
	_, oobn, _, _, err := syscall.Recvmsg(carrier[1], make([]byte, 1), oob, 0)
	if err != nil {
		return err
	}
	msgs, err := syscall.ParseSocketControlMessage(oob[:oobn])
	if err != nil || len(msgs) != 1 {
		return fmt.Errorf("no descriptor arrived: %v", err)
	}
	fds, err := syscall.ParseUnixRights(&msgs[0])
	if err != nil || len(fds) != 1 {
		return fmt.Errorf("no descriptor arrived: %v", err)
	}
	defer func() { _ = syscall.Close(fds[0]) }()
	if _, err := syscall.Write(fds[0], []byte("x")); err != nil {
		return err
	}
	buf := make([]byte, 1)
	if _, err := syscall.Read(stream[0], buf); err != nil {
		return err
	}
	if buf[0] != 'x' {
		return errors.New("the passed descriptor carried the wrong byte")
	}
	return nil
}

// verify asks the platform verifier about a certificate no root signed.
// The only good answer is UnknownAuthorityError: any other error means the
// verifier could not be asked.
func verify() error {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return err
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "sandbox-probe"},
		DNSNames:     []string{"probe.invalid"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return err
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		return err
	}
	_, err = cert.Verify(x509.VerifyOptions{DNSName: "probe.invalid"})
	var unknown x509.UnknownAuthorityError
	if errors.As(err, &unknown) {
		return nil
	}
	if err == nil {
		return errors.New("a self-signed certificate verified against the system roots")
	}
	return fmt.Errorf("platform verifier: %w", err)
}

// settle is how long launch waits before it checks the command still runs.
const settle = 2 * time.Second

// launch is the stand-in for aviaryd. See the package comment.
func launch(args []string) int {
	if len(args) < 2 {
		fmt.Println("usage: sandbox-probe launch <kinds> <command> [arguments]")
		return exitUsage
	}
	var mine, theirs []*os.File
	defer func() {
		for _, f := range append(mine, theirs...) {
			_ = f.Close()
		}
	}()
	for _, kind := range strings.Split(args[0], ",") {
		var a, b *os.File
		switch kind {
		case "dgram", "stream":
			t := syscall.SOCK_STREAM
			if kind == "dgram" {
				t = syscall.SOCK_DGRAM
			}
			fds, err := syscall.Socketpair(syscall.AF_UNIX, t, 0)
			if err != nil {
				fmt.Println("launch: socketpair:", err)
				return exitOther
			}
			a, b = os.NewFile(uintptr(fds[0]), kind), os.NewFile(uintptr(fds[1]), kind)
		case "pipe":
			r, w, err := os.Pipe()
			if err != nil {
				fmt.Println("launch: pipe:", err)
				return exitOther
			}
			a, b = w, r
		case "records":
			r, w, err := os.Pipe()
			if err != nil {
				fmt.Println("launch: pipe:", err)
				return exitOther
			}
			// The command writes its records here; read them so it never blocks.
			go func() { _, _ = io.Copy(io.Discard, r) }()
			a, b = r, w
		default:
			fmt.Println("launch: unknown descriptor kind", kind)
			return exitUsage
		}
		mine, theirs = append(mine, a), append(theirs, b)
	}
	cmd := exec.Command(args[1], args[2:]...)
	cmd.Stdout, cmd.Stderr, cmd.ExtraFiles = os.Stdout, os.Stderr, theirs
	if err := cmd.Start(); err != nil {
		fmt.Println("launch: start:", err)
		return exitOther
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		fmt.Println("launch: the command ended before SIGTERM:", describe(cmd, err))
		return 12
	case <-time.After(settle):
	}
	_ = cmd.Process.Signal(syscall.SIGTERM)
	select {
	case err := <-done:
		ws, _ := cmd.ProcessState.Sys().(syscall.WaitStatus)
		if ws.Signaled() {
			fmt.Println("launch: the command was killed:", describe(cmd, err))
			return 12
		}
		fmt.Println("launch: the command was running and exited after SIGTERM with status", ws.ExitStatus())
		return ws.ExitStatus()
	case <-time.After(10 * time.Second):
		_ = cmd.Process.Kill()
		<-done
		fmt.Println("launch: the command ignored SIGTERM and was killed")
		return 12
	}
}

// serve is the test's loopback listener. See the package comment.
func serve(args []string) int {
	var seconds int
	if len(args) != 1 {
		fmt.Println("usage: sandbox-probe serve <seconds>")
		return exitUsage
	}
	if _, err := fmt.Sscan(args[0], &seconds); err != nil || seconds <= 0 {
		fmt.Println("usage: sandbox-probe serve <seconds>")
		return exitUsage
	}
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		fmt.Println("serve:", err)
		return exitOther
	}
	fmt.Printf("port %d\n", l.Addr().(*net.TCPAddr).Port)
	time.AfterFunc(time.Duration(seconds)*time.Second, func() { _ = l.Close() })
	for {
		c, err := l.Accept()
		if err != nil {
			return exitAllowed
		}
		_ = c.Close()
	}
}

func describe(cmd *exec.Cmd, err error) string {
	if cmd.ProcessState != nil {
		return cmd.ProcessState.String()
	}
	return fmt.Sprint(err)
}

func read(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	st, err := f.Stat()
	if err != nil {
		return err
	}
	if st.IsDir() {
		_, err = f.Readdirnames(1)
	} else {
		_, err = f.Read(make([]byte, 1))
	}
	if errors.Is(err, io.EOF) {
		return nil
	}
	return err
}

func write(path string) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	_, err = f.Write([]byte("sandbox-probe\n"))
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}
