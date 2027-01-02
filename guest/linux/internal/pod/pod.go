// Package pod is the guest program in a pod of a cluster: the first process of the agent's container, which connects out to the keeper of its run, builds the
// program's network, and starts the program as an ordinary user.
//
// It is four processes of one binary:
//
//   - Init is process 1. It reaps, passes signals on and ends the pod when the second ends.
//   - Guest holds the link, the tap device and the filter, and speaks for the machine.
//   - Launch gives up every right and then becomes the program. It is started for each program.
//   - RunFiles moves files, as the program's user: it is started by Launch as a program is.
package pod

import (
	"context"
	"io"
	"syscall"

	"github.com/iRavenIO/aviary/go/link"
)

// The words of the command line that lead here.
const (
	InitCommand   = "--pod"
	GuestCommand  = "--pod-guest"
	LaunchCommand = "pod-launch"
	FilesCommand  = "pod-files"
	// FilesLive follows FilesCommand while programs of the run can still change the files.
	FilesLive = "live"
)

// LinkFolder holds what the guest needs to find its keeper and to prove which run it is. See LoadLink.
const LinkFolder = "/run/aviary/link"

// Device is the program's network device. Read and Write take one Ethernet frame each.
type Device interface {
	io.ReadWriter
	// Carrier plugs the device in, or pulls it out. Pulled out, the kernel throws away every packet.
	Carrier(on bool) error
}

// Machine is the pod as Session sees it. Only a real pod does what it promises.
type Machine interface {
	// CanaryClosed tries the keeper's canary once.
	CanaryClosed(ctx context.Context, address string) bool
	// Probe tries each address and gives those that accepted a connection.
	Probe(ctx context.Context, addresses []string) []string
	// Build makes the program's network, with the filter, and gives its device, which is pulled out.
	Build(ctx context.Context, c link.Configure) (Device, error)
	// Start starts a program as the ordinary user, without any right. When ctx ends first, it starts none.
	Start(ctx context.Context, s link.Start) (Process, error)
	// Modes gives each permission mode that the hook of an agent reports, until stop is called.
	Modes(said func(mode string)) (stop func(), err error)
	// Signs lets the programs ask for a signature, until stop is called. ask gives the reply to one message of an SSH agent, or nil.
	Signs(logf func(format string, a ...any), ask func(ctx context.Context, message []byte) []byte) (stop func(), err error)
	// SignalAll sends a signal to every process of the program. It gives syscall.ESRCH when there is none.
	SignalAll(sig syscall.Signal) error
	// Halt makes every process of the program stand still, or go on, but for those that Start made for files.
	Halt(on bool) error
	// Drops says how many packets the filter threw away.
	Drops(ctx context.Context) (uint64, error)
}

// Process is a program that was started.
type Process interface {
	// Input is nil when the program has none.
	Input() io.WriteCloser
	// Outputs gives the output and the error output. The second is nil with a terminal.
	Outputs() (out, errOut Output)
	Signal(sig syscall.Signal) error
	Resize(s link.Size) error
	// Wait gives the exit status, or the number of the signal that ended it.
	Wait() (status, signal int)
}
