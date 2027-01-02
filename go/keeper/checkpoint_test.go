package keeper

import (
	"bytes"
	"context"
	"crypto/sha512"
	"encoding/hex"
	"io"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// keeping is a core that takes files.
type keeping struct {
	Core
	mu    sync.Mutex
	names []string
	last  []byte
	no    error
}

func (k *keeping) PutFile(_ context.Context, kind, name string, r io.Reader) (intake.File, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.no != nil {
		return intake.File{}, k.no
	}
	b, err := io.ReadAll(r)
	sum := sha512.Sum384(b)
	k.names, k.last = append(k.names, kind+" "+name), b
	return intake.File{Kind: kind, Name: name, Size: int64(len(b)), SHA384: hex.EncodeToString(sum[:])}, err
}

// writing is a machine whose files change: with each request it says the next of the texts, or fails with the next code.
func writing(t *testing.T, said ...string) *filesGuest {
	var mu sync.Mutex
	at := 0
	return newFilesGuest(t, nil, func(m link.Message, s *link.Stream) {
		mu.Lock()
		now := said[min(at, len(said)-1)]
		at++
		mu.Unlock()
		if m, is := m.(link.Result); !is || m.Form != link.ChangesForm || m.MaxBytes != intake.MaxCheckpoint {
			t.Errorf("%+v", m)
		}
		if code, is := strings.CutPrefix(now, "!"); is {
			tell(s, link.Failed{Code: code, Error: "words of the machine"})
			return
		}
		tellFiles(s, []link.Entry{aFile("a", now)}, now)
	})
}

func TestACheckpoint(t *testing.T) {
	core, dir := &keeping{}, t.TempDir()
	c := checkpoints{pause: time.Millisecond, dir: dir, core: core}
	g := writing(t, "one", "one", "!changed", "!changed", "two", "!changed")
	first, err := c.one(t.Context(), g.machineFiles, "")
	if err != nil || read(t, core.last) != "deleted.json=[] files/a=one" {
		t.Fatalf("%v, %q", err, core.last)
	}
	if at, is := (intake.File{Kind: "result", Name: strings.TrimPrefix(core.names[0], "result ")}).Checkpoint(); !is || time.Since(at) > time.Minute {
		t.Errorf("the name %q", core.names[0])
	}
	if again, err := c.one(t.Context(), g.machineFiles, first); err != nil || again != first || len(core.names) != 1 {
		t.Errorf("nothing changed, and it was sent again: %v, %v", err, core.names)
	}
	// A file that goes away while it is read: the third try holds.
	second, err := c.one(t.Context(), g.machineFiles, first)
	if err != nil || second == first || !bytes.Contains([]byte(read(t, core.last)), []byte("two")) {
		t.Errorf("%v, %q", err, core.last)
	}
	if _, err := c.one(t.Context(), g.machineFiles, second); err == nil || whyNot(err) != "the files changed while they were read" {
		t.Errorf("%v", err)
	}
	if left, _ := filepath.Glob(filepath.Join(dir, "*")); len(left) != 0 {
		t.Errorf("the volume keeps %v", left)
	}
}

// What goes wrong is a line in the log and nothing else, and the next one is made all the same.
func TestACheckpointThatIsNotKept(t *testing.T) {
	for name, c := range map[string]struct {
		said []string
		no   error
		want string
	}{
		"too large": {[]string{"!" + link.FailedTooLarge}, nil, "the changes are larger than 268435456 bytes"},
		"refused":   {[]string{"!" + link.FailedOther}, nil, "the machine did not give its changes"},
		"no room":   {[]string{"one"}, &intake.Fault{Code: intake.CodeRefused, Message: "no room"}, "the core did not take it: no room"},
	} {
		t.Run(name, func(t *testing.T) {
			ctx, stop := context.WithCancel(t.Context())
			defer stop()
			lines := make(chan run.Record, 100)
			over := make(chan struct{})
			go func() {
				defer close(over)
				checkpoints{every: time.Millisecond, pause: time.Millisecond, dir: t.TempDir(), core: &keeping{no: c.no}, record: func(_ context.Context, r run.Record) error {
					lines <- r
					return nil
				}}.run(ctx, writing(t, c.said...).machineFiles)
			}()
			for range 2 {
				select {
				case r := <-lines:
					if r.Attrs["reason"] != c.want || r.Kind != "system" || r.Outcome != "error" {
						t.Errorf("%+v", r)
					}
					if _, err := savedOf(r); err != nil {
						t.Error(err)
					}
				case <-time.After(20 * time.Second):
					t.Fatal("no line")
				}
			}
			stop()
			<-over
		})
	}
}

// The checkpoints end before the result is taken, and with the machine.
func TestTheEndOfTheCheckpoints(t *testing.T) {
	for _, by := range []string{"the run", "the machine"} {
		ended := make(chan struct{})
		m := &machine{lost: make(chan struct{}), cfg: machineConfig{checkpoints: func(ctx context.Context) {
			<-ctx.Done()
			close(ended)
		}}}
		m.check()
		if by == "the machine" {
			close(m.lost)
			<-ended
		}
		if err := m.checked(t.Context()); err != nil {
			t.Errorf("%s: %v", by, err)
		}
		select {
		case <-ended:
		default:
			t.Errorf("%s: a checkpoint goes on", by)
		}
	}
}
