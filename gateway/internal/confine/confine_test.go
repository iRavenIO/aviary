package confine

import (
	"encoding/binary"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/net/bpf"
)

const testPID = 4242

var helpers = []Helper{Netstack, Proxy, Injector}

// ask runs the filter in the interpreter of golang.org/x/net/bpf. That reads
// words in network order and the kernel in its own, so each word is written
// in network order here; the offsets are the kernel's.
func ask(t *testing.T, vm *bpf.VM, arch, nr uint32, args ...uint64) uint32 {
	t.Helper()
	data := make([]byte, 64)
	binary.BigEndian.PutUint32(data[0:], nr)
	binary.BigEndian.PutUint32(data[4:], arch)
	for i, a := range args {
		binary.BigEndian.PutUint32(data[16+8*i:], uint32(a))
		binary.BigEndian.PutUint32(data[20+8*i:], uint32(a>>32))
	}
	r, err := vm.Run(data)
	if err != nil {
		t.Fatal(err)
	}
	return uint32(r)
}

func machine(t *testing.T, goarch string, h Helper) *bpf.VM {
	t.Helper()
	prog, err := program(goarch, Rules(h), testPID)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := bpf.Assemble(prog); err != nil {
		t.Fatal(err)
	}
	vm, err := bpf.NewVM(prog)
	if err != nil {
		t.Fatal(err)
	}
	return vm
}

// kernelNumbers reads the numbers of every call from golang.org/x/sys/unix,
// which generates them from the kernel.
func kernelNumbers(t *testing.T, goarch string) map[string]uint32 {
	t.Helper()
	out, err := exec.Command("go", "list", "-m", "-f", "{{.Dir}}", "golang.org/x/sys").Output()
	if err != nil {
		t.Skipf("needs the go command and the module's source: %v", err)
	}
	src, err := os.ReadFile(filepath.Join(strings.TrimSpace(string(out)), "unix", "zsysnum_linux_"+goarch+".go"))
	if err != nil {
		t.Fatal(err)
	}
	all := map[string]uint32{}
	for _, m := range regexp.MustCompile(`SYS_(\w+)\s+= (\d+)`).FindAllStringSubmatch(string(src), -1) {
		n, _ := strconv.Atoi(m[2])
		all[strings.ToLower(m[1])] = uint32(n)
	}
	if len(all) < 300 {
		t.Fatalf("only %d calls found", len(all))
	}
	return all
}

// TestOnlyTheListPasses asks for every call Linux has, on both processors.
// With no arguments the calls with conditions are refused too, but for those
// whose condition is that a bit is not set.
func TestOnlyTheListPasses(t *testing.T) {
	for goarch, arch := range archValue {
		all := kernelNumbers(t, goarch)
		for call := range numbers {
			if n, _ := number(goarch, call); all[call] != n {
				t.Errorf("%s %s: number %d, the kernel's is %d", goarch, call, n, all[call])
			}
		}
		for _, h := range helpers {
			vm := machine(t, goarch, h)
			listed := map[string]bool{}
			for _, r := range Rules(h) {
				listed[r.Call] = true
				if r.Why == "" {
					t.Errorf("%s: %s has no reason", h, r.Call)
				}
				if got := ask(t, vm, arch, all[r.Call]); len(r.Any) == 0 && got != retAllow {
					t.Errorf("%s %s: %s gets %#x", goarch, h, r.Call, got)
				}
			}
			for call, nr := range all {
				if got := ask(t, vm, arch, nr); !listed[call] && got != retEPERM {
					t.Errorf("%s %s: %s is not listed and gets %#x", goarch, h, call, got)
				}
				if got := ask(t, vm, arch^1, nr); got != retKill {
					t.Errorf("%s %s: %s of another processor gets %#x", goarch, h, call, got)
				}
				if goarch == "amd64" {
					if got := ask(t, vm, arch, nr|x32); got != retKill {
						t.Errorf("%s: %s of x32 gets %#x", h, call, got)
					}
				}
			}
			// By name, so that a later entry in a list is noticed.
			for _, call := range []string{"seccomp", "prctl", "io_uring_setup", "io_uring_enter", "io_uring_register",
				"execve", "execveat", "clone3", "ptrace", "process_vm_writev", "kill", "pidfd_getfd", "bpf", "listen",
				"accept4", "memfd_create", "unshare", "setns", "mount"} {
				if _, ok := all[call]; !ok || listed[call] {
					t.Errorf("%s: %s known %v, listed %v", h, call, ok, listed[call])
				}
			}
			if h != Injector {
				for _, call := range []string{"socket", "connect", "bind", "sendto", "sendmmsg", "openat", "setsockopt"} {
					if listed[call] {
						t.Errorf("%s: %s is listed", h, call)
					}
				}
			}
		}
	}
}

func TestArguments(t *testing.T) {
	const junk = 0xdead_0000_0000_0000 // the kernel ignores it in an int
	yes, no := uint32(retAllow), uint32(retEPERM)
	for _, tc := range []struct {
		name string
		call string
		args []uint64
		// want is the answer for av-netstack and av-proxy, then av-injector.
		want, injector uint32
	}{
		{"pair of streams", "socketpair", []uint64{1, 1 | 0x80800}, yes, yes},
		{"pair of streams, junk above", "socketpair", []uint64{1 | junk, 1 | junk}, yes, yes},
		{"pair of datagrams", "socketpair", []uint64{1, 2}, no, no},
		{"pair of another family", "socketpair", []uint64{2, 1}, no, no},
		{"TCP", "socket", []uint64{2, 1 | 0x80800}, no, yes},
		{"UDP over IPv6", "socket", []uint64{10, 2}, no, yes},
		{"raw", "socket", []uint64{2, 3}, no, no},
		{"own addresses", "socket", []uint64{16, 3 | 0x80000, 0}, no, yes},
		{"another netlink", "socket", []uint64{16, 3, 9}, no, no},
		{"a Unix socket", "socket", []uint64{1, 1}, no, no},
		{"vsock", "socket", []uint64{40, 1}, no, no},
		{"bind netlink", "bind", []uint64{3, 0, 12}, no, yes},
		{"bind IPv4", "bind", []uint64{3, 0, 16}, no, no},
		{"read a file", "openat", []uint64{0xffffff9c, 0, 0x80000}, no, yes},
		{"write a file", "openat", []uint64{0xffffff9c, 0, 1}, no, no},
		{"create a file", "openat", []uint64{0xffffff9c, 0, 0x40}, no, no},
		{"a thread", "clone", []uint64{0x50f00}, yes, yes},
		{"a thread on amd64", "clone", []uint64{0xd0f00}, yes, yes},
		{"a process", "clone", []uint64{17}, no, no},
		{"a thread in new namespaces", "clone", []uint64{0x50f00 | 0x40000000}, no, no},
		{"memory", "mmap", []uint64{0, 4096, 3}, yes, yes},
		{"memory to run", "mmap", []uint64{0, 4096, 5}, no, no},
		{"make memory run", "mprotect", []uint64{0, 4096, 4}, no, no},
		{"signal itself", "tgkill", []uint64{testPID, 7, 23}, yes, yes},
		{"signal another", "tgkill", []uint64{1, 1, 9}, no, no},
		{"copy a descriptor", "fcntl", []uint64{3, 1030}, yes, yes},
		{"set an owner", "fcntl", []uint64{3, 8, 1}, no, no},
	} {
		for goarch, arch := range archValue {
			nr, err := number(goarch, tc.call)
			if err != nil {
				t.Fatal(err)
			}
			for _, h := range helpers {
				want := tc.want
				if h == Injector {
					want = tc.injector
				}
				if got := ask(t, machine(t, goarch, h), arch, nr, tc.args...); got != want {
					t.Errorf("%s, %s on %s: %#x, want %#x", tc.name, h, goarch, got, want)
				}
			}
		}
	}
}

// TestOnlyNetstackCannotTakeADescriptor: nobody can hand it a socket.
func TestOnlyNetstackCannotTakeADescriptor(t *testing.T) {
	for _, h := range helpers {
		nr, _ := number("arm64", "recvmsg")
		got := ask(t, machine(t, "arm64", h), archValue["arm64"], nr)
		if (got == retAllow) == (h == Netstack) {
			t.Errorf("%s: recvmsg gets %#x", h, got)
		}
	}
}

func TestNoFilterHere(t *testing.T) {
	if runtime.GOOS == "linux" {
		t.Skip("Linux has one")
	}
	for _, h := range helpers {
		if err := Apply(h); !errors.Is(err, ErrUnsupported) {
			t.Errorf("%s: %v", h, err)
		}
	}
}

func TestBadPrograms(t *testing.T) {
	if Rules("other") != nil {
		t.Error("an unknown helper has a list")
	}
	if _, err := program("riscv64", Rules(Proxy), 1); !errors.Is(err, ErrUnsupported) {
		t.Errorf("another processor: %v", err)
	}
	for _, rules := range [][]Rule{nil, {{Call: "nothing"}}, {{Call: "read"}, {Call: "read"}}} {
		if _, err := program("arm64", rules, 1); err == nil {
			t.Errorf("%v was taken", rules)
		}
	}
}
