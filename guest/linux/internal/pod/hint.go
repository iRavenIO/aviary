package pod

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

// ProbeCommand is what the kubelet starts in the container to ask how far the guest is. The answer is the exit status:
// 0 for yes. It is a hint for the person who looks at the pod, and nothing is decided by it: the keeper goes by the
// link alone.
//
//	aviary-guest probe started   the guest has spoken to its keeper
//	aviary-guest probe ready     the program of the run runs
const ProbeCommand = "probe"

const hintFile = "phase"

// phase is how far the guest is. It has a file in the guest's own folder, which only root may enter.
type phase string

const (
	phaseNone    phase = ""
	phaseStarted phase = "started"
	phaseReady   phase = "ready"
	phaseOver    phase = "over" // the program has ended, and nothing starts any more
)

func (p phase) line() string { return "aviary-guest phase: " + string(p) + "\n" }

// tell keeps the phase for the probe. It goes one way only. What fails here is said and changes nothing else.
func (g *Guest) tell(p phase) {
	order := map[phase]int{phaseNone: 0, phaseStarted: 1, phaseReady: 2, phaseOver: 3}
	g.phaseMu.Lock()
	defer g.phaseMu.Unlock()
	if order[p] <= order[g.phase] {
		return
	}
	g.phase = p
	if err := writeHint(g.cfg.State, p); err != nil {
		g.cfg.Logf("the hint for the kubelet: %v", err)
	}
}

func writeHint(folder string, p phase) error {
	if err := ownFolder(folder); err != nil {
		return err
	}
	next := filepath.Join(folder, hintFile+".next")
	if err := os.WriteFile(next, []byte(p.line()), 0o600); err != nil {
		return err
	}
	return os.Rename(next, filepath.Join(folder, hintFile))
}

// Probe answers the kubelet. It believes only a file that belongs to its own user, root, and that nobody else can write:
// the program of the run can make no such file. It can at most hide the real one, and then the answer is no.
func Probe(folder, what string, errOut io.Writer) int {
	want := map[string][]phase{"started": {phaseStarted, phaseReady, phaseOver}, "ready": {phaseReady}}[what]
	if want == nil {
		_, _ = fmt.Fprintf(errOut, "usage: aviary-guest %s started|ready\n", ProbeCommand)
		return 2
	}
	have := readHint(filepath.Join(folder, hintFile))
	for _, p := range want {
		if have == p.line() {
			return 0
		}
	}
	_, _ = fmt.Fprintf(errOut, "aviary-guest: not %s\n", what)
	return 1
}

func readHint(path string) string {
	// O_NONBLOCK, since a pipe in its place would hold the open.
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return ""
	}
	defer func() { _ = f.Close() }()
	fi, err := f.Stat()
	if err != nil {
		return ""
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok || !fi.Mode().IsRegular() || int(st.Uid) != os.Geteuid() || st.Nlink != 1 || fi.Mode().Perm()&0o022 != 0 {
		return ""
	}
	b, _ := io.ReadAll(io.LimitReader(f, 100))
	return string(b)
}
