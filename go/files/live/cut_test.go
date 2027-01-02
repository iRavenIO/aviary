package live

import (
	"errors"
	"fmt"
	"io/fs"
	"math/rand/v2"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// cut is a stream that breaks after so many bytes in both directions together.
type cut struct {
	net.Conn
	left *int64
}

var errCut = errors.New("cut")

func (c cut) use(n int) error {
	if *c.left -= int64(n); *c.left < 0 { // one goroutine reads and one writes: a race here only moves the cut
		_ = c.Conn.Close()
		return errCut
	}
	return nil
}

func (c cut) Read(b []byte) (int, error) {
	n, err := c.Conn.Read(b)
	return n, errors.Join(err, c.use(n))
}

func (c cut) Write(b []byte) (int, error) {
	n, err := c.Conn.Write(b)
	return n, errors.Join(err, c.use(n))
}

// whole is a content that tells when a part of it is missing.
func whole(r *rand.Rand, mark string) string {
	text := strings.Repeat(mark+" ", r.IntN(3000))
	return fmt.Sprintf("%d:%s", len(text), text)
}

// state reads a folder, and fails for a file that is not whole and for what this package left behind.
func stateOf(t *testing.T, root string) map[string]string {
	t.Helper()
	all := map[string]string{}
	err := filepath.WalkDir(root, func(name string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		p, _ := filepath.Rel(root, name)
		info, err := d.Info()
		if err != nil {
			return err
		}
		switch {
		case p == ".":
		case strings.Contains(p, hidden):
			if d.IsDir() {
				return fs.SkipDir
			}
		case d.IsDir():
			all[p] = "folder"
		case d.Type() == fs.ModeSymlink:
			target, err := os.Readlink(name)
			all[p] = "link " + target
			return err
		default:
			b, err := os.ReadFile(name)
			if err != nil {
				return err
			}
			size, text, _ := strings.Cut(string(b), ":")
			if size != fmt.Sprint(len(text)) {
				t.Errorf("half a file: %s", p)
			}
			all[p] = info.Mode().String() + string(b)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return all
}

// Both sides change at random while the line is cut again and again. No half file is ever seen, nothing that one side wrote
// and the other did not touch is lost, and in the end both are the same.
func TestTheLineIsCutEverywhere(t *testing.T) {
	seed := uint64(time.Now().UnixNano()) //nolint:gosec // any number will do
	t.Logf("seed %d", seed)
	r := rand.New(rand.NewPCG(seed, 1))
	p := newPair(t)
	_ = p.w.Close()
	// Each side has files of its own, and both have some in common.
	wrote := map[string]string{}
	change := func(root, side string, turn int) {
		for range 6 {
			dir := []string{side, side + "/deep/er", "both"}[r.IntN(3)]
			name := filepath.Join(dir, fmt.Sprint(r.IntN(8)))
			full := filepath.Join(root, name)
			if r.IntN(4) == 0 {
				_ = os.RemoveAll(full)
				delete(wrote, name)
				continue
			}
			text := whole(r, fmt.Sprintf("%s-%d", side, turn))
			put(t, root, name, text)
			if dir != "both" {
				wrote[name] = text
			}
		}
	}
	for turn := range 60 {
		change(p.mac, "mac", turn)
		change(p.box, "box", turn)
		a, b := net.Pipe()
		left := int64(r.IntN(120_000))
		served := make(chan struct{})
		go func() { defer close(served); _ = Box{Dir: p.box, Phase: PhaseLast}.Serve(t.Context(), b) }()
		_, _ = p.sync.Run(t.Context(), cut{a, &left})
		_ = a.Close()
		<-served
		if r.IntN(4) == 0 { // the program on the Mac ends too
			if err := errors.Join(p.sync.Close(), p.sync.Open(t.Context())); err != nil {
				t.Fatal(err)
			}
		}
		stateOf(t, p.mac)
		stateOf(t, p.box)
		if err := Choose(p.state, []string{TakeMac, TakeRun}[r.IntN(2)], nil); err != nil {
			t.Fatal(err)
		}
	}
	p.connect(PhaseRun)
	for p.rounds(); p.sync.status.Waiting(); p.rounds() {
		if err := Choose(p.state, TakeRun, nil); err != nil {
			t.Fatal(err)
		}
	}
	mac, box := stateOf(t, p.mac), stateOf(t, p.box)
	for name, text := range mac {
		if box[name] != text {
			t.Errorf("%s is another one in the run", name)
		}
	}
	for name := range box {
		if _, is := mac[name]; !is {
			t.Errorf("%s is in the run alone", name)
		}
	}
	for name, text := range wrote {
		if !strings.HasSuffix(mac[name], text) {
			t.Errorf("%s is lost", name)
		}
	}
}
