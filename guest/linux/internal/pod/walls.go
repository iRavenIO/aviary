package pod

import (
	"fmt"

	"golang.org/x/net/bpf"
)

// The system call filter of the program. The packet filter, the routes and the tap device hold only what goes
// through the pod's own network. A socket of another family goes past all of it: AF_VSOCK leads to the node, and
// in a Kata pod to its agent. So the program gets the families it needs and no other. io_uring makes a
// socket without the call for it, and a call in the form of another processor has other numbers: both are off.
//
// The filter is not a list of all that a program may do. Everything else stays allowed.

// The values of Linux, by number, since the test runs where there is no Linux.
const (
	familyUnix    = 1
	familyIPv4    = 2
	familyIPv6    = 10
	familyNetlink = 16 // how a program asks for its interfaces and routes; it cannot change them

	noFamily = 97 // EAFNOSUPPORT: programs know it from a kernel without that family
	noCall   = 38 // ENOSYS: programs use other calls then

	answerAllow = 0x7fff0000
	answerErrno = 0x00050000
	answerKill  = 0x80000000 // the process

	// Offsets in struct seccomp_data. Both processors store the low half of an argument first, and the
	// kernel reads no more than that half of a family.
	numberAt = 0
	archAt   = 4
	firstAt  = 16

	// x32Calls marks the calls of the x32 form, which has the same processor value as amd64.
	x32Calls = 0x40000000
)

// wall is one refusal: the call, by its number on each processor, and what its first argument may be.
type wall struct {
	name         string
	amd64, arm64 uint32
	families     []uint32 // none: always refused
	errno        uint32
}

var walls = []wall{
	{"socket", 41, 198, []uint32{familyUnix, familyIPv4, familyIPv6, familyNetlink}, noFamily},
	{"socketpair", 53, 199, []uint32{familyUnix}, noFamily},
	{"io_uring_setup", 425, 425, nil, noCall},
}

// wallProgram makes the filter for a processor.
func wallProgram(processor string) ([]bpf.RawInstruction, error) {
	arch := map[string]uint32{"amd64": 0xc000003e, "arm64": 0xc00000b7}[processor]
	if arch == 0 {
		return nil, fmt.Errorf("no system call filter for the processor %s", processor)
	}
	p := []bpf.Instruction{
		bpf.LoadAbsolute{Off: archAt, Size: 4},
		bpf.JumpIf{Cond: bpf.JumpEqual, Val: arch, SkipTrue: 1},
		bpf.RetConstant{Val: answerKill},
		bpf.LoadAbsolute{Off: numberAt, Size: 4},
	}
	if processor == "amd64" {
		p = append(p, bpf.JumpIf{Cond: bpf.JumpGreaterOrEqual, Val: x32Calls, SkipFalse: 1}, bpf.RetConstant{Val: answerKill})
	}
	for _, w := range walls {
		number := w.amd64
		if processor == "arm64" {
			number = w.arm64
		}
		body := []bpf.Instruction{}
		if len(w.families) > 0 {
			body = append(body, bpf.LoadAbsolute{Off: firstAt, Size: 4})
			for i, f := range w.families {
				// To the allow after the refusal.
				body = append(body, bpf.JumpIf{Cond: bpf.JumpEqual, Val: f, SkipTrue: uint8(len(w.families) - i)})
			}
		}
		body = append(body, bpf.RetConstant{Val: answerErrno | w.errno})
		if len(w.families) > 0 {
			body = append(body, bpf.RetConstant{Val: answerAllow})
		}
		p = append(p, bpf.JumpIf{Cond: bpf.JumpEqual, Val: number, SkipFalse: uint8(len(body))})
		p = append(p, body...)
	}
	return bpf.Assemble(append(p, bpf.RetConstant{Val: answerAllow}))
}
