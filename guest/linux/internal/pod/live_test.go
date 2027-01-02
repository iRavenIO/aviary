package pod

import (
	"io"
	"os"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/files/live"
	"github.com/iRavenIO/aviary/go/link"
)

// A folder on a Mac goes through a whole run: the first copy, the time of the program, and its last changes.
func TestALiveFolder(t *testing.T) {
	work, mac := workFolder(t), t.TempDir()
	put := func(name, text string) {
		t.Helper()
		if err := os.WriteFile(name, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		old := time.Now().Add(-time.Minute)
		if err := os.Chtimes(name, old, old); err != nil {
			t.Fatal(err)
		}
	}
	has := func(name, text string) func() bool {
		return func() bool { b, err := os.ReadFile(name); return err == nil && string(b) == text }
	}
	if err := os.Mkdir(work, 0o700); err != nil {
		t.Fatal(err)
	}
	put(mac+"/a", "mac")
	s := &live.Sync{Dir: mac, State: t.TempDir(), Pause: 10 * time.Millisecond}
	if err := s.Open(t.Context()); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = s.Close() }()

	p := startPod(t, &fakeMachine{}, nil)
	k := p.keeper.greet()
	k.configure()
	phase := func(id, phase string) error {
		stream, err := k.link.OpenChannel(t.Context(), link.FilesChannel, id)
		if err != nil {
			return err
		}
		defer func() { _ = stream.Close() }()
		if err := link.WriteMessage(stream, link.Live{Path: work, Phase: phase}); err != nil {
			return err
		}
		got, err := s.Run(t.Context(), stream)
		if err == nil && got != phase {
			t.Errorf("the phase %s ended as %s", phase, got)
		}
		if err == nil {
			_, err = io.Copy(io.Discard, stream)
		}
		return err
	}
	if err := phase("one", link.LiveFirst); err != nil {
		t.Fatal(err)
	}
	if !has(work+"/a", "mac")() {
		t.Error("the program would start without the files")
	}
	k.send(shell(link.MainExec, "cd "+work+"; echo box > b; exec sleep 100"))
	want[link.Started](k)
	if err := phase("late", link.LiveFirst); err == nil {
		t.Error("a first copy beside the program")
	}
	during := make(chan error, 1)
	go func() { during <- phase("two", link.LiveRun) }()
	eventually(t, "the file of the program is on the Mac", has(mac+"/b", "box\n"))
	put(mac+"/a", "again")
	eventually(t, "the file of the person is in the run", has(work+"/a", "again"))
	k.send(link.Stop{})
	want[link.Exited](k)
	want[link.Stopped](k)
	if err := <-during; err == nil {
		t.Error("the end of the run was an end in order")
	}
	put(work+"/b", "the last word")
	if err := phase("three", link.LiveLast); err != nil {
		t.Fatal(err)
	}
	if !has(mac+"/b", "the last word")() {
		t.Error("the last change did not come")
	}
}
