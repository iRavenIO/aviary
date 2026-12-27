package pod

import (
	"errors"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
)

type standKernel struct {
	calls []string
	has   capSets
	left  []string
	fails string
}

func (k *standKernel) did(what string) error {
	k.calls = append(k.calls, what)
	if what == k.fails {
		return syscall.EPERM
	}
	return nil
}
func (k *standKernel) DropBounding(c int) error { return k.did("bounding " + strconv.Itoa(c)) }
func (k *standKernel) ClearAmbient() error      { return k.did("ambient") }
func (k *standKernel) NoNewPrivileges() error   { return k.did("no new privileges") }
func (k *standKernel) Walls() error             { return k.did("walls") }
func (k *standKernel) Caps() (capSets, error)   { return k.has, nil }
func (k *standKernel) SetCaps(c capSets) error  { k.has = c; return k.did("capset") }
func (k *standKernel) Holding(uint64) ([]string, error) {
	return k.left, k.did("look")
}

func full() capSets { return capSets{^uint64(0), ^uint64(0), ^uint64(0)} }

func TestBeforeRootStartsNoRightOverTheNetworkIsLeft(t *testing.T) {
	k := &standKernel{has: full()}
	var r rootRun
	counted := 0
	tool := func() (uint64, error) { counted++; return 7, nil }
	if n, _ := r.count(tool); n != 7 {
		t.Fatal("no count before root")
	}
	if err := r.begin(k); err != nil {
		t.Fatal(err)
	}
	// The bounding set first, since dropping from it needs the right that the sets lose afterwards.
	want := []string{"bounding 12", "bounding 27", "bounding 8", "ambient", "capset", "no new privileges", "walls", "look"}
	if !slices.Equal(k.calls, want) {
		t.Errorf("the calls: %v", k.calls)
	}
	for _, s := range []uint64{k.has.effective, k.has.permitted, k.has.inheritable} {
		if s&(1<<12|1<<27|1<<8) != 0 || s&(1<<5) == 0 {
			t.Errorf("the sets: %x", s)
		}
	}
	if n, err := r.count(tool); n != 0 || err != nil || counted != 1 {
		t.Errorf("a tool of the image ran after root: %d %v %d", n, err, counted)
	}
}

func TestNoRootWhereARightCannotBeGivenUp(t *testing.T) {
	for name, k := range map[string]*standKernel{
		"the bounding set": {has: full(), fails: "bounding 12"},
		"capset":           {has: full(), fails: "capset"},
		"the filter":       {has: full(), fails: "walls"},
		"the look":         {has: full(), fails: "look"},
		"somebody keeps":   {has: full(), left: []string{"/proc/1/task/1/status"}},
	} {
		var r rootRun
		if err := r.begin(k); err == nil {
			t.Errorf("%s: root starts", name)
		}
	}
}

func TestTheStatusOfAThread(t *testing.T) {
	status := func(state, bounding string) string {
		return "State:\t" + state + "\nCapInh:\t0\nCapPrm:\t0\nCapEff:\t0\nCapBnd:\t" + bounding + "\nCapAmb:\t0\n"
	}
	for name, c := range map[string]struct {
		text string
		want bool
	}{
		"clean":              {status("S", "00000000000000c0"), false},
		"net_admin":          {status("S", "0000000000001000"), true},
		"mknod":              {status("R", "0000000008000000"), true},
		"a thread that ends": {status("Z", "0000000000001000"), false},
		"no sets":            {"State:\tS\n", true},
		"nonsense":           {strings.Replace(status("S", "0"), "CapEff:\t0", "CapEff:\tx", 1), true},
	} {
		if got := holds(c.text, networkCaps); got != c.want {
			t.Errorf("%s: %v", name, got)
		}
	}
}

// A run as root can leave a process of another user: the program's user may not signal it, root may.
func TestSignalsOfARunAsRoot(t *testing.T) {
	root := func(int, syscall.Signal) error { return nil }
	program := func(int, syscall.Signal) error { return syscall.EPERM }
	if err := signalHow(true, -1, syscall.SIGKILL, root, program); err != nil {
		t.Errorf("as root: %v", err)
	}
	if err := signalHow(false, -1, syscall.SIGKILL, root, program); !errors.Is(err, syscall.EPERM) {
		t.Errorf("an ordinary run signals as the program's user: %v", err)
	}
}

// Process 1 empties every set, also where it may not change the bounding set.
func TestTheFirstProcessKeepsNothing(t *testing.T) {
	for name, k := range map[string]*standKernel{
		"may change the bounding set": {has: full()},
		"may not":                     {has: full(), fails: "bounding 0"},
	} {
		if err := giveUpAll(k); err != nil || k.has != (capSets{}) || !slices.Contains(k.calls, "no new privileges") || !slices.Contains(k.calls, "ambient") {
			t.Errorf("%s: %v %+v %v", name, err, k.has, k.calls[len(k.calls)-3:])
		}
	}
}
