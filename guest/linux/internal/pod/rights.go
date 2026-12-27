package pod

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
	"sync"
	"syscall"
)

// A run whose program is root can change every file of the image, also the tools that this program starts and the
// ones that the kubelet would start in the container. So before such a program starts, no process of the pod keeps a
// right over the network, and this program starts no tool of the image any more.

// The rights that nothing in the pod keeps then, by their number in Linux.
const (
	capSetPCap  = 8 // only to drop the other two from the bounding set, and then itself
	capNetAdmin = 12
	capMknod    = 27
	lastCap     = 63

	networkCaps = uint64(1)<<capSetPCap | 1<<capNetAdmin | 1<<capMknod
)

// capSets are the sets that a thread can set itself.
type capSets struct{ effective, permitted, inheritable uint64 }

// rightsKernel is what giving up rights asks of the kernel. Every call holds for all threads of the process.
type rightsKernel interface {
	DropBounding(c int) error
	ClearAmbient() error
	Caps() (capSets, error)
	SetCaps(capSets) error
	NoNewPrivileges() error
	// Walls loads the system call filter of walls.go. It needs no new privileges.
	Walls() error
	// Holding names the threads of the pod that have one of these rights in any set.
	Holding(mask uint64) ([]string, error)
}

// giveUpNetwork takes the rights over the network from this process for good, and then looks that no thread of the
// pod has one. The bounding set comes first: dropping from it needs a right that goes afterwards.
func giveUpNetwork(k rightsKernel) error {
	for _, c := range []int{capNetAdmin, capMknod, capSetPCap} {
		if err := k.DropBounding(c); err != nil {
			return fmt.Errorf("the bounding set: %w", err)
		}
	}
	if err := k.ClearAmbient(); err != nil {
		return fmt.Errorf("the ambient capabilities: %w", err)
	}
	has, err := k.Caps()
	if err != nil {
		return fmt.Errorf("the capabilities: %w", err)
	}
	has.effective &^= networkCaps
	has.permitted &^= networkCaps
	has.inheritable &^= networkCaps
	if err := errors.Join(k.SetCaps(has), k.NoNewPrivileges()); err != nil {
		return fmt.Errorf("the capabilities: %w", err)
	}
	// The guest needs no socket of a family that the filter refuses, and whatever it starts gets the filter with it.
	if err := k.Walls(); err != nil {
		return fmt.Errorf("the system call filter: %w", err)
	}
	left, err := k.Holding(networkCaps)
	if err != nil {
		return fmt.Errorf("the rights of the pod: %w", err)
	}
	if len(left) > 0 {
		return fmt.Errorf("a right over the network is left in %s", strings.Join(left, ", "))
	}
	return nil
}

// giveUpAll takes every right from process 1, which needs none: it reaps, and passes a signal to the guest of the
// same user. Without the right to change the bounding set the other sets are emptied all the same; a run as root
// has that right, and giveUpNetwork looks at the result.
func giveUpAll(k rightsKernel) error {
	for c := range lastCap + 1 {
		if k.DropBounding(c) != nil {
			break
		}
	}
	return errors.Join(k.ClearAmbient(), k.SetCaps(capSets{}), k.NoNewPrivileges())
}

// holds says whether the text of a status file of a thread shows one of the rights. A thread that ended holds
// nothing; a file without the sets is taken as holding all.
func holds(status string, mask uint64) bool {
	seen := 0
	for line := range strings.Lines(status) {
		name, value, _ := strings.Cut(line, ":")
		value = strings.TrimSpace(value)
		switch name {
		case "State":
			if strings.HasPrefix(value, "Z") || strings.HasPrefix(value, "X") {
				return false
			}
		case "CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb":
			n, err := strconv.ParseUint(value, 16, 64)
			if err != nil || n&mask != 0 {
				return true
			}
			seen++
		}
	}
	return seen != 5
}

// rootRun is whether the run's own program is root. From then on no tool of the image is started.
type rootRun struct {
	mu     sync.Mutex
	on     bool
	gaveUp bool
}

// begin is called before a program starts as root. An error means that it must not start.
func (r *rootRun) begin(k rightsKernel) error {
	r.mu.Lock() // a count that runs now ends first
	defer r.mu.Unlock()
	r.on = true
	if r.gaveUp {
		return nil
	}
	if err := giveUpNetwork(k); err != nil {
		return err
	}
	r.gaveUp = true
	return nil
}

// count runs the tool that reads the filter's counter, unless the run's program is root: then nothing is counted.
func (r *rootRun) count(tool func() (uint64, error)) (uint64, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.on {
		return 0, nil
	}
	return tool()
}

// signalHow sends a signal. A program that is root can leave processes of any user, and the guest, as root with
// CAP_KILL, reaches all of them; else it takes the program's user for the call, since the pod has no right to signal
// another.
func signalHow(root bool, pid int, sig syscall.Signal, asRoot, asProgramUser func(int, syscall.Signal) error) error {
	if root {
		return asRoot(pid, sig)
	}
	return asProgramUser(pid, sig)
}
