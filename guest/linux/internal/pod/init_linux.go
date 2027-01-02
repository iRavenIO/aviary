//go:build linux

package pod

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"syscall"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/guest/linux/internal/podfiles"
	"golang.org/x/sys/unix"
)

// hide keeps every other process from this one's memory, where the key of the link is.
func hide() error { return unix.Prctl(unix.PR_SET_DUMPABLE, 0, 0, 0, 0) }

// Init is process 1 of the container. It does as little as it can, since the kernel ends the whole pod with
// it: that is the last way to end a program that nothing else ends.
func Init(errOut io.Writer) int {
	fail := func(err error) int {
		_, _ = fmt.Fprintf(errOut, "aviary-guest: %v\n", err)
		return 1
	}
	if os.Getpid() != 1 || os.Geteuid() != 0 {
		return fail(errors.New(InitCommand + " must be the first process of a container, as root"))
	}
	if err := hide(); err != nil {
		return fail(err)
	}
	ends := make(chan os.Signal, 1)
	signal.Notify(ends, syscall.SIGTERM, syscall.SIGINT)
	// The environment of the container is not passed on: the guest needs nothing from it.
	guest, err := os.StartProcess(ownFile, []string{"aviary-guest", GuestCommand}, &os.ProcAttr{
		Dir: "/", Env: []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin"}, Files: []*os.File{os.Stdin, os.Stdout, os.Stderr},
	})
	if err != nil {
		return fail(err)
	}
	pid := guest.Pid
	// Nothing that process 1 does needs a right, and it must not keep one beside a program that is root.
	if err := giveUpAll(threads{}); err != nil {
		_ = unix.Kill(pid, unix.SIGKILL)
		return fail(fmt.Errorf("the rights of the first process: %w", err))
	}
	go func() {
		for range ends {
			_ = unix.Kill(pid, unix.SIGTERM)
		}
	}()
	return reap(pid)
}

// reap takes every process that ends in the pod, and returns the status of the guest once that ends.
func reap(guest int) int {
	for {
		var ws unix.WaitStatus
		pid, err := unix.Wait4(-1, &ws, 0, nil)
		switch {
		case errors.Is(err, unix.EINTR):
		case err != nil:
			return 1
		case pid == guest && ws.Exited():
			return ws.ExitStatus()
		case pid == guest:
			return 128 + int(ws.Signal())
		}
	}
}

// RunFiles does one request about files with the rights of the program. live is the word of podfiles.Serve.
func RunFiles(live bool) int {
	// Not a wall: the program has the same rights. It only keeps it from changing an answer on its way.
	if err := hide(); err != nil {
		return 1
	}
	return podfiles.Serve(os.Stdin, os.Stdout, live)
}

// RunGuest is the guest itself, the one child of Init.
func RunGuest(version string, errOut io.Writer) int {
	logf := func(format string, args ...any) {
		_, _ = fmt.Fprintf(errOut, "aviary-guest: "+format+"\n", args...)
	}
	if os.Getppid() != 1 || os.Geteuid() != 0 {
		logf("%s is started by %s only", GuestCommand, InitCommand)
		return 1
	}
	if err := hide(); err != nil {
		logf("%v", err)
		return 1
	}
	way, err := LoadLink(LinkFolder)
	if err != nil {
		logf("%v", err)
		return 1
	}
	way.Config.Resume = link.DefaultResume // until the keeper says another
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM)
	defer stop()
	g := NewGuest(Config{
		Dial: func() (*link.Link, error) {
			return link.Guest(way.Config, func(ctx context.Context) (net.Conn, error) {
				return new(net.Dialer).DialContext(ctx, "tcp", way.Keeper.String())
			})
		},
		Machine: &machine{keeper: way.Keeper},
		Version: version,
		Logf:    logf,
	})
	if err := g.Run(ctx); err != nil {
		logf("%v", err)
		return 1
	}
	return 0
}
