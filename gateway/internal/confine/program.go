package confine

import (
	"errors"
	"fmt"

	"golang.org/x/net/bpf"
)

// ErrUnsupported says that this system has no filter for a helper. The
// helper must not start over named sockets then.
var ErrUnsupported = errors.New("no system call filter here")

// Offsets in struct seccomp_data. Both processors store the low half of an
// argument first.
const (
	offNumber = 0
	offArch   = 4
	offArgs   = 16
)

// What the filter answers.
const (
	retAllow = 0x7fff0000
	retEPERM = 0x00050000 | 1
	retKill  = 0x80000000 // the whole process, not one thread
)

// x32 marks a call of the x32 interface, which has the same processor value
// as amd64 and numbers of its own.
const x32 = 0x40000000

// archValue is AUDIT_ARCH_X86_64 and AUDIT_ARCH_AARCH64.
var archValue = map[string]uint32{"amd64": 0xc000003e, "arm64": 0xc00000b7}

func number(goarch, call string) (uint32, error) {
	n, ok := numbers[call]
	if !ok {
		return 0, fmt.Errorf("no number for the call %s", call)
	}
	if goarch == "amd64" {
		return n.amd64, nil
	}
	return n.arm64, nil
}

// program builds the filter of rules for goarch and the process pid.
func program(goarch string, rules []Rule, pid uint32) ([]bpf.Instruction, error) {
	arch, ok := archValue[goarch]
	if !ok {
		return nil, fmt.Errorf("%w: processor %s", ErrUnsupported, goarch)
	}
	if len(rules) == 0 {
		return nil, errors.New("an empty list")
	}
	out := []bpf.Instruction{
		bpf.LoadAbsolute{Off: offArch, Size: 4},
		bpf.JumpIf{Cond: bpf.JumpEqual, Val: arch, SkipTrue: 1},
		bpf.RetConstant{Val: retKill},
		bpf.LoadAbsolute{Off: offNumber, Size: 4},
	}
	if goarch == "amd64" {
		out = append(out,
			bpf.JumpIf{Cond: bpf.JumpGreaterOrEqual, Val: x32, SkipFalse: 1},
			bpf.RetConstant{Val: retKill})
	}
	seen := map[string]bool{}
	for _, r := range rules {
		if seen[r.Call] {
			return nil, fmt.Errorf("%s is listed twice", r.Call)
		}
		seen[r.Call] = true
		nr, err := number(goarch, r.Call)
		if err != nil {
			return nil, err
		}
		body := decide(r, pid)
		if len(body) > 255 {
			return nil, fmt.Errorf("the conditions of %s are too long", r.Call)
		}
		out = append(out, bpf.JumpIf{Cond: bpf.JumpNotEqual, Val: nr, SkipTrue: uint8(len(body))})
		out = append(out, body...)
	}
	return append(out, bpf.RetConstant{Val: retEPERM}), nil
}

// decide returns the instructions for a call whose number matched. They
// always end the filter, so the loaded number is not needed again.
func decide(r Rule, pid uint32) []bpf.Instruction {
	if len(r.Any) == 0 {
		return []bpf.Instruction{bpf.RetConstant{Val: retAllow}}
	}
	var out []bpf.Instruction
	for _, set := range r.Any {
		out = append(out, all(set, pid)...)
	}
	return append(out, bpf.RetConstant{Val: retEPERM})
}

// all returns the instructions that allow the call when every condition of
// set holds and go on behind themselves when one does not.
func all(set Args, pid uint32) []bpf.Instruction {
	type word struct{ off, mask, want uint32 }
	var words []word
	for _, c := range set {
		want := c.Want
		if c.Self {
			want = uint64(pid)
		}
		for half := range uint32(2) {
			mask := uint32(c.Mask >> (32 * half))
			if mask != 0 {
				words = append(words, word{offArgs + 8*uint32(c.Arg) + 4*half, mask, uint32(want>>(32*half)) & mask})
			}
		}
	}
	// Built from the end, so each jump knows how much is behind it.
	out := []bpf.Instruction{bpf.RetConstant{Val: retAllow}}
	for i := len(words) - 1; i >= 0; i-- {
		w := words[i]
		check := []bpf.Instruction{bpf.LoadAbsolute{Off: w.off, Size: 4}}
		if w.mask != low32 {
			check = append(check, bpf.ALUOpConstant{Op: bpf.ALUOpAnd, Val: w.mask})
		}
		check = append(check, bpf.JumpIf{Cond: bpf.JumpNotEqual, Val: w.want, SkipTrue: uint8(len(out))})
		out = append(check, out...)
	}
	return out
}
