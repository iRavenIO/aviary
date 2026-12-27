package keeper

import (
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const asRoot = `{"program":{"kind":"command","argv":["true"]},"interaction":"none","life":"task","settings":{"run.guest.user":"root"}}`

func atVM(more ...func(*Config)) func(*Config) {
	return func(c *Config) {
		c.Run.Level = "vm"
		c.Isolation = &Isolation{RuntimeClass: "kata", Nodes: []NodeKernel{{Name: "n1", Kernel: "7.0.0-node", BootID: "boot-n1", MayRun: true}, {Name: "n2", Kernel: "6.18.0-other", BootID: "boot-n2"}, {Name: "n3"}}}
		for _, m := range more {
			m(c)
		}
	}
}

func vmHello() link.Hello { return link.Hello{Kernel: "6.18.0-guest", BootID: "boot-guest"} }

func ran(g *guest, _ link.Start) { g.run("", "", 0) }

func TestAMachineOfItsOwnIsWrittenDown(t *testing.T) {
	t.Parallel()
	g := &guest{hello: vmHello(), onStart: ran}
	b := newBench(t, request, g, atVM())
	b.ends(run.Completed, run.EndExited)
	var found bool
	for _, r := range b.core.records() {
		if r.Attrs["note"] == "machine" {
			found = r.Attrs["level"] == "vm" && r.Attrs["runtimeClass"] == "kata" && r.Attrs["kernel"] == "6.18.0-guest"
		}
		if r.Attrs["note"] == "root" {
			t.Error("root that nobody asked for")
		}
	}
	if !found || g.start == nil || g.start.Root {
		t.Errorf("no record of the machine, or the start %+v: %+v", g.start, b.core.records())
	}
}

// Nothing is given to a machine that is not one: not the certificate, not the inputs and not the program.
func TestAContainerWhereAVMWasAskedFor(t *testing.T) {
	t.Parallel()
	for name, hello := range map[string]link.Hello{
		"the kernel of the node":               {Kernel: "6.18.0-guest", BootID: "boot-n1"},
		"the same release as the node":         {Kernel: "7.0.0-node", BootID: "boot-guest"},
		"a guest that says nothing":            {},
		"a guest that says no boot id":         {Kernel: "6.18.0-guest"},
		"the boot id of the node, shouty":      {Kernel: "6.18.0-guest", BootID: "BOOT-N1"},
		"the kernel of a node it cannot be on": {Kernel: "6.18.0-guest", BootID: "boot-n2"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			g := &guest{hello: hello, onStart: stays}
			b := newBench(t, request, g, atVM())
			b.over()
			g.mu.Lock()
			defer g.mu.Unlock()
			if b.run.State != run.Failed || g.start != nil || g.config.MAC != "" {
				t.Errorf("the run is %s, the machine got %+v and %+v", b.run.State, g.config, g.start)
			}
		})
	}
}

func TestRootAtTheLevelVM(t *testing.T) {
	t.Parallel()
	g := &guest{hello: vmHello(), onStart: ran}
	b := newBench(t, asRoot, g, atVM(func(c *Config) { c.Root = true }))
	b.ends(run.Completed, run.EndExited)
	var text string
	for _, r := range b.core.records() {
		if r.Attrs["note"] == "root" && r.Attrs["grantedBy"] == "ClusterPolicy" && r.Actor != "" {
			text = r.Summary
		}
	}
	// The walls inside the machine do not count any more, and the record says which.
	if g.start == nil || !g.start.Root || !strings.Contains(text, "the tunnel and the filter of the pod do not count") {
		t.Errorf("the start %+v, the record %q: %+v", g.start, text, b.core.records())
	}
}

func TestNoRootWhereTheOwnNodeAnswers(t *testing.T) {
	t.Parallel()
	g := &guest{hello: vmHello(), onStart: stays}
	// Nobody saw the node listen, so it is not known that the cluster's rule covers it.
	b := newBench(t, asRoot, g, atVM(func(c *Config) { c.Root, c.Walls.Nodes = true, nil }))
	b.over()
	if b.run.State != run.Failed || g.start != nil {
		t.Errorf("the run is %s, started %+v", b.run.State, g.start)
	}
}

func TestRootAndVMAreRefusedAtTheStart(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		body   string
		change func(*Config)
		says   string
	}{
		"vm and nothing of its place": {request, func(c *Config) { c.Run.Level = "vm" }, "nothing is said of its place"},
		"root below vm":               {asRoot, func(c *Config) { c.Root = true }, "only at the level vm"},
		"root that nobody grants":     {asRoot, atVM(), "gives no root"},
	} {
		t.Run(name, func(t *testing.T) {
			req, _, err := run.ParseRequest([]byte(c.body))
			if err != nil {
				t.Fatal(err)
			}
			cfg := Config{Request: req, Run: run.Run{Level: "container"}}
			c.change(&cfg)
			_, err = New(cfg)
			if err == nil || !strings.Contains(err.Error(), c.says) {
				t.Errorf("%v", err)
			}
		})
	}
}

// A node on which the machine cannot stand, with no boot id or with the guest's release, fails no run elsewhere.
func TestOtherNodesDoNotStopARun(t *testing.T) {
	i := atVMNodes()
	if why := i.shares(link.Hello{Kernel: "6.18.0-other", BootID: "boot-guest"}); why != "" {
		t.Error(why)
	}
}

func atVMNodes() *Isolation {
	c := Config{}
	atVM()(&c)
	return c.Isolation
}
