package pod

import (
	"encoding/binary"
	"testing"

	"golang.org/x/net/bpf"
)

// ask runs a filter as the kernel does. The interpreter reads numbers with the high byte first and the
// kernel in the order of the processor, so each field is laid down in the order that the interpreter reads.
func ask(t *testing.T, processor string, arch, number uint32, first uint64) uint32 {
	t.Helper()
	raw, err := wallProgram(processor)
	if err != nil {
		t.Fatal(err)
	}
	p, all := bpf.Disassemble(raw)
	if !all {
		t.Fatal("the filter cannot be read back")
	}
	vm, err := bpf.NewVM(p)
	if err != nil {
		t.Fatal(err)
	}
	var data [64]byte
	binary.BigEndian.PutUint32(data[0:], number)
	binary.BigEndian.PutUint32(data[4:], arch)
	binary.BigEndian.PutUint32(data[16:], uint32(first))
	binary.BigEndian.PutUint32(data[20:], uint32(first>>32))
	got, err := vm.Run(data[:])
	if err != nil {
		t.Fatal(err)
	}
	return uint32(got)
}

func TestTheSystemCallsOfTheProgram(t *testing.T) {
	const amd64, arm64, i386, arm = 0xc000003e, 0xc00000b7, 0x40000003, 0x40000028
	const refusedFamily, refusedCall = answerErrno | noFamily, answerErrno | noCall
	type call struct {
		what   string
		number uint32
		first  uint64
		want   uint32
	}
	for processor, c := range map[string]struct {
		arch    uint32
		foreign []uint32
		calls   []call
	}{
		"amd64": {amd64, []uint32{i386, arm64, 0}, []call{
			{"read", 0, 40, answerAllow}, {"execve", 59, 0, answerAllow}, {"clone", 56, 0, answerAllow},
			{"connect", 42, 3, answerAllow}, {"ptrace", 101, 0, answerAllow}, {"epoll_wait", 232, 0, answerAllow},
			{"io_uring_setup", 425, 8, refusedCall},
			{"read in the x32 form", x32Calls, 0, answerKill}, {"socket in the x32 form", x32Calls + 41, 2, answerKill},
		}},
		"arm64": {arm64, []uint32{arm, amd64, 0}, []call{
			{"read", 63, 40, answerAllow}, {"execve", 221, 0, answerAllow}, {"clone", 220, 0, answerAllow},
			{"connect", 203, 3, answerAllow}, {"io_uring_setup", 425, 8, refusedCall},
			{"41 is no socket here", 41, 40, answerAllow},
		}},
	} {
		socket, pair := uint32(41), uint32(53)
		if processor == "arm64" {
			socket, pair = 198, 199
		}
		for family := range uint64(64) {
			want, wantPair := uint32(refusedFamily), uint32(refusedFamily)
			switch family {
			case 1:
				want, wantPair = answerAllow, answerAllow
			case 2, 10, 16:
				want = answerAllow
			}
			c.calls = append(c.calls, call{"socket", socket, family, want}, call{"socketpair", pair, family, wantPair},
				// The kernel does not look at the high half, so neither may hide the family.
				call{"socket with a high half", socket, family | 1<<32, want})
		}
		c.calls = append(c.calls, call{"socket with a negative family", socket, 0xffffffff, refusedFamily})
		for _, one := range c.calls {
			if got := ask(t, processor, c.arch, one.number, one.first); got != one.want {
				t.Errorf("%s: %s(%d) gives %#x, want %#x", processor, one.what, one.first, got, one.want)
			}
		}
		for _, arch := range c.foreign {
			if got := ask(t, processor, arch, 0, 0); got != answerKill {
				t.Errorf("%s: a call of the processor %#x gives %#x", processor, arch, got)
			}
		}
	}
	if _, err := wallProgram("riscv64"); err == nil {
		t.Error("a processor without numbers has a filter")
	}
}
