package run

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/clean"
	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// fakeClock records the timers of root grants; fire runs the last one.
type fakeClock struct {
	mu    sync.Mutex
	waits []time.Duration
	fs    []func()
}

func (c *fakeClock) after(d time.Duration, f func()) func() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.waits = append(c.waits, d)
	c.fs = append(c.fs, f)
	return func() bool { return true }
}

func (c *fakeClock) fire(t *testing.T) {
	t.Helper()
	c.mu.Lock()
	if len(c.fs) == 0 {
		c.mu.Unlock()
		t.Fatal("no timer")
	}
	f := c.fs[len(c.fs)-1]
	c.mu.Unlock()
	f()
}

// grantDir makes a sudoers.d stand-in and returns the grant path in it.
func grantDir(t *testing.T) string {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "sudoers.d")
	if err := os.Mkdir(dir, 0o750); err != nil {
		t.Fatal(err)
	}
	return filepath.Join(dir, "aviary-run")
}

// rootRunner opens an access socket whose host answers every request with
// allowed and grant. It returns the runner, the socket, the grant path, the
// clock and the requests the host saw.
func rootRunner(t *testing.T, allowed bool, grant string) (*Runner, string, string, *fakeClock, chan proto.AccessRequest) {
	t.Helper()
	clock := &fakeClock{}
	grantPath := grantDir(t)
	seen := make(chan proto.AccessRequest, 8)
	r, sock := accessRunner(t, Config{RootGrantPath: grantPath, RootGrantAfter: clock.after}, nil)
	r.OnAccessRequest(func(_ context.Context, req proto.AccessRequest) (bool, string) {
		seen <- req
		return allowed, grant
	})
	return r, sock, grantPath, clock, seen
}

const (
	rootLine    = `{"kind":"root","target":"root","argv":["/bin/echo","install","-y","jq"]}` + "\n"
	releaseLine = `{"kind":"root-release","target":"root","argv":["/bin/echo","install","-y","jq"]}` + "\n"
	releaseAll  = `{"kind":"root-release","target":"root"}` + "\n"
	rootShown   = "/bin/echo install -y jq"
	rootRule    = "agent ALL=(root) NOPASSWD: /bin/echo install -y jq\n"
	sessionRule = "agent ALL=(ALL) NOPASSWD: ALL\n"
)

// onceFile is the file of the n-th grant "once".
func onceFile(path string, n int) string { return fmt.Sprintf("%s-once-%d", path, n) }

// assertFile checks a grant file: exact content, mode 0440, no temporary
// file beside it.
func assertGrantFile(t *testing.T, path, content string) {
	t.Helper()
	info, err := os.Lstat(path)
	if err != nil {
		t.Fatalf("no grant file: %v", err)
	}
	if !info.Mode().IsRegular() || info.Mode().Perm() != 0o440 {
		t.Fatalf("mode %v", info.Mode())
	}
	got, err := os.ReadFile(path)
	if err != nil || string(got) != content {
		t.Fatalf("content %q, %v", got, err)
	}
	if _, err := os.Lstat(tempGrantPath(path)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the temporary file was left: %v", err)
	}
}

// assertGrant checks the session file.
func assertGrant(t *testing.T, path string) { t.Helper(); assertGrantFile(t, path, sessionRule) }

func assertNoGrant(t *testing.T, path string) {
	t.Helper()
	if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("grant file present: %v", err)
	}
}

// assertNoGrants checks that the folder holds no grant at all.
func assertNoGrants(t *testing.T, path string) {
	t.Helper()
	entries, err := os.ReadDir(filepath.Dir(path))
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		t.Errorf("left in the folder: %s", e.Name())
	}
}

// Review B1: the host sees the command the guest rendered from the list, and
// "once" writes a rule for exactly that command, not for every command.
func TestRootRequestRoundTripWritesTheCommandRule(t *testing.T) {
	_, sock, path, clock, seen := rootRunner(t, true, proto.AccessGrantOnce)
	if got := askAccess(t, sock, []byte(rootLine)); got != "allowed\n" {
		t.Fatalf("answer %q", got)
	}
	req := <-seen
	if req.Kind != proto.AccessKindRoot || req.Target != proto.AccessTargetRoot || req.Port != 0 || req.Reason != rootShown {
		t.Fatalf("forwarded %+v", req)
	}
	assertGrantFile(t, onceFile(path, 1), rootRule)
	assertNoGrant(t, path)
	if len(clock.waits) != 1 || clock.waits[0] != time.Minute {
		t.Fatalf("timers %v", clock.waits)
	}
}

// Negative (review B1, S2): the agent's own words never reach the person for
// root; a line with only a reason is refused without a frame.
func TestRootReasonIsNotTheCommand(t *testing.T) {
	_, sock, path, _, seen := rootRunner(t, true, proto.AccessGrantOnce)
	line := `{"kind":"root","target":"root","reason":"apt-get install -y jq"}` + "\n"
	if got := askAccess(t, sock, []byte(line)); got != "denied\n" {
		t.Fatalf("answer %q", got)
	}
	line = `{"kind":"root","target":"root","reason":"apt-get install -y jq","argv":["/bin/echo","hi"]}` + "\n"
	askAccess(t, sock, []byte(line))
	if req := <-seen; req.Reason != "/bin/echo hi" {
		t.Fatalf("shown %q", req.Reason)
	}
	if len(seen) != 0 {
		t.Fatal("the reason-only line reached the host")
	}
	_ = path
}

// Review S2: argument borders cannot be lost: a word with a space is never
// sent to the host (a rule cannot name it), so the words shown are the words
// run.
func TestRootShownTextKeepsArgumentBorders(t *testing.T) {
	_, sock, _, _, seen := rootRunner(t, false, "")
	if got := askAccess(t, sock, []byte(`{"kind":"root","target":"root","argv":["/bin/sh","-c","a b","c"]}`+"\n")); got != "denied\n" {
		t.Fatalf("answer %q", got)
	}
	askAccess(t, sock, []byte(`{"kind":"root","target":"root","argv":["/bin/sh","-c","a","b'c"]}`+"\n"))
	if got := (<-seen).Reason; got != `/bin/sh -c a 'b'\''c'` {
		t.Fatalf("shown %q", got)
	}
	if len(seen) != 0 {
		t.Fatal("a word with a space reached the host")
	}
}

// Negative (review S2): a command whose text would be cut is never allowed
// once, even when the host answers once.
func TestRootCutCommandIsNotAllowedOnce(t *testing.T) {
	_, sock, path, _, seen := rootRunner(t, true, proto.AccessGrantOnce)
	long := `{"kind":"root","target":"root","argv":["/bin/echo","` + strings.Repeat("a", proto.AccessReasonBytes) + `"]}` + "\n"
	if got := askAccess(t, sock, []byte(long)); got != "denied\n" {
		t.Fatalf("answer %q", got)
	}
	if req := <-seen; !strings.HasSuffix(req.Reason, proto.AccessReasonCutMark) || len(req.Reason) > proto.AccessReasonBytes {
		t.Fatalf("shown %q", req.Reason)
	}
	assertNoGrants(t, path)
}

// Negative (review B1): a command a rule cannot name exactly is denied
// without a frame, rather than widened.
func TestRootUnsafeCommandsAreDeniedWithoutAFrame(t *testing.T) {
	_, sock, path, _, seen := rootRunner(t, true, proto.AccessGrantOnce)
	for _, argv := range []string{
		`["bin/echo"]`, `["./echo"]`, `["/bin/../bin/echo"]`, `["/no/such/program"]`,
		`["/bin/echo","a b"]`, `["/bin/echo","*"]`, `["/bin/echo",""]`, `["/bin/echo","a\\b"]`,
		`["/bin/echo","^x$"]`, `["/bin/echo","a\u202eb"]`, `["/bin/echo","a\nb"]`,
		`["/usr/local/bin/sudo","-i"]`, `["sudoedit","/etc/shadow"]`,
	} {
		line := `{"kind":"root","target":"root","argv":` + argv + `}` + "\n"
		if got := askAccess(t, sock, []byte(line)); got != "denied\n" {
			t.Fatalf("%s: answer %q", argv, got)
		}
	}
	if len(seen) != 0 {
		t.Fatalf("%d unsafe commands reached the host", len(seen))
	}
	assertNoGrants(t, path)
}

func TestRootOnceIsRemovedOnRelease(t *testing.T) {
	_, sock, path, _, seen := rootRunner(t, true, proto.AccessGrantOnce)
	askAccess(t, sock, []byte(rootLine))
	assertGrantFile(t, onceFile(path, 1), rootRule)
	if got := askAccess(t, sock, []byte(releaseLine)); got != "allowed\n" {
		t.Fatalf("release answer %q", got)
	}
	assertNoGrants(t, path)
	// The release is local: the host saw only the request.
	if len(seen) != 1 {
		t.Fatalf("host saw %d requests", len(seen))
	}
}

// Negative: a release of another command keeps the grant; a release without
// a command ends every grant "once".
func TestRootReleaseOfAnotherCommandKeepsTheGrant(t *testing.T) {
	_, sock, path, _, _ := rootRunner(t, true, proto.AccessGrantOnce)
	askAccess(t, sock, []byte(rootLine))
	askAccess(t, sock, []byte(`{"kind":"root-release","target":"root","argv":["/bin/echo","other"]}`+"\n"))
	askAccess(t, sock, []byte(`{"kind":"root-release","target":"root","argv":["bin/bad"]}`+"\n"))
	assertGrantFile(t, onceFile(path, 1), rootRule)
	askAccess(t, sock, []byte(releaseAll))
	assertNoGrants(t, path)
}

// A missing grant field counts as once.
func TestRootWithoutGrantIsOnce(t *testing.T) {
	_, sock, path, _, _ := rootRunner(t, true, "")
	askAccess(t, sock, []byte(rootLine))
	assertGrantFile(t, onceFile(path, 1), rootRule)
	assertNoGrant(t, path)
	askAccess(t, sock, []byte(releaseLine))
	assertNoGrants(t, path)
}

// Two open grants of the same command: each release ends one.
func TestRootOnceCountsOpenGrants(t *testing.T) {
	_, sock, path, _, _ := rootRunner(t, true, proto.AccessGrantOnce)
	askAccess(t, sock, []byte(rootLine))
	askAccess(t, sock, []byte(rootLine))
	askAccess(t, sock, []byte(releaseLine))
	assertGrantFile(t, onceFile(path, 2), rootRule)
	askAccess(t, sock, []byte(releaseLine))
	assertNoGrants(t, path)
	// A release with nothing open does nothing harmful.
	askAccess(t, sock, []byte(releaseLine))
	assertNoGrants(t, path)
}

func TestRootOnceExpiresAfterAMinute(t *testing.T) {
	_, sock, path, clock, _ := rootRunner(t, true, proto.AccessGrantOnce)
	askAccess(t, sock, []byte(rootLine))
	assertGrantFile(t, onceFile(path, 1), rootRule)
	clock.fire(t)
	assertNoGrants(t, path)
}

// Negative: the timer of a grant already released does not end a later one.
func TestRootStaleTimerDoesNothing(t *testing.T) {
	_, sock, path, clock, _ := rootRunner(t, true, proto.AccessGrantOnce)
	askAccess(t, sock, []byte(rootLine))
	askAccess(t, sock, []byte(releaseLine))
	askAccess(t, sock, []byte(rootLine))
	clock.mu.Lock()
	first := clock.fs[0]
	clock.mu.Unlock()
	first()
	assertGrantFile(t, onceFile(path, 2), rootRule)
}

func TestRootSessionSurvivesReleaseAndExpiry(t *testing.T) {
	_, sock, path, clock, _ := rootRunner(t, true, proto.AccessGrantSession)
	askAccess(t, sock, []byte(rootLine))
	assertGrant(t, path)
	askAccess(t, sock, []byte(releaseLine))
	askAccess(t, sock, []byte(releaseAll))
	assertGrant(t, path)
	if len(clock.fs) != 0 {
		t.Fatal("a session grant set a timer")
	}
}

func TestRootGrantIsRemovedAtRunEnd(t *testing.T) {
	r, sock, path, _, _ := rootRunner(t, true, proto.AccessGrantSession)
	askAccess(t, sock, []byte(rootLine))
	assertGrant(t, path)
	r.closeAccessRequests()
	assertNoGrants(t, path)
}

func TestRootOnceGrantIsRemovedAtStop(t *testing.T) {
	r, sock, path, _, _ := rootRunner(t, true, proto.AccessGrantOnce)
	askAccess(t, sock, []byte(rootLine))
	assertGrantFile(t, onceFile(path, 1), rootRule)
	r.Stop()
	assertNoGrants(t, path)
}

func TestRootGrantIsRemovedAtStop(t *testing.T) {
	r, sock, path, _, _ := rootRunner(t, true, proto.AccessGrantSession)
	askAccess(t, sock, []byte(rootLine))
	assertGrant(t, path)
	r.Stop()
	assertNoGrants(t, path)
}

// Review N1: a grant left by a crashed guest process, session or once, is
// removed when the next process makes its runner.
func TestNewRemovesLeftOverGrants(t *testing.T) {
	path := grantDir(t)
	for _, p := range []string{path, onceFile(path, 4), tempGrantPath(onceFile(path, 5))} {
		if err := os.WriteFile(p, []byte(sessionRule), 0o440); err != nil {
			t.Fatal(err)
		}
	}
	keep := filepath.Join(filepath.Dir(path), "other")
	if err := os.WriteFile(keep, []byte("x\n"), 0o440); err != nil {
		t.Fatal(err)
	}
	New(Config{RootGrantPath: path, Log: func(string, ...any) {}})
	entries, _ := os.ReadDir(filepath.Dir(path))
	if len(entries) != 1 || entries[0].Name() != "other" {
		t.Fatalf("left %v", entries)
	}
}

// Negative: a denied request writes nothing.
func TestRootDeniedWritesNothing(t *testing.T) {
	_, sock, path, _, _ := rootRunner(t, false, proto.AccessGrantSession)
	if got := askAccess(t, sock, []byte(rootLine)); got != "denied\n" {
		t.Fatalf("answer %q", got)
	}
	assertNoGrants(t, path)
}

// Negative: with no grant path, root is denied without a frame.
func TestRootWithoutGrantPathIsDeniedWithoutAFrame(t *testing.T) {
	asked := false
	_, sock := accessRunner(t, Config{}, func(context.Context, proto.AccessRequest) bool {
		asked = true
		return true
	})
	if got := askAccess(t, sock, []byte(rootLine)); got != "denied\n" || asked {
		t.Fatalf("answer %q, asked %v", got, asked)
	}
}

// Negative: a root request for another target or with a port is denied
// without a frame.
func TestRootBadLinesAreDeniedWithoutAFrame(t *testing.T) {
	_, sock, path, _, seen := rootRunner(t, true, proto.AccessGrantSession)
	for _, line := range []string{
		`{"kind":"root","target":"admin","argv":["/bin/echo"]}`, `{"kind":"root","target":"root","port":22,"argv":["/bin/echo"]}`,
	} {
		if got := askAccess(t, sock, []byte(line+"\n")); got != "denied\n" {
			t.Fatalf("%s: answer %q", line, got)
		}
	}
	if len(seen) != 0 {
		t.Fatal("a bad line reached the host")
	}
	assertNoGrants(t, path)
}

// Negative: the writer refuses a folder that is a link, a folder others may
// write and a check that fails, and does not follow a link planted at the
// temporary name.
func TestWriteRootGrantGuards(t *testing.T) {
	t.Run("linked folder", func(t *testing.T) {
		real := filepath.Dir(grantDir(t))
		link := filepath.Join(t.TempDir(), "sudoers.d")
		if err := os.Symlink(real, link); err != nil {
			t.Fatal(err)
		}
		if err := writeRootGrant(filepath.Join(link, "aviary-run"), sessionRule, nil); err == nil {
			t.Fatal("wrote through a linked folder")
		}
		assertNoGrant(t, filepath.Join(real, "aviary-run"))
	})
	t.Run("folder others may write", func(t *testing.T) {
		path := grantDir(t)
		if err := os.Chmod(filepath.Dir(path), 0o777); err != nil {
			t.Fatal(err)
		}
		if err := writeRootGrant(path, sessionRule, nil); err == nil {
			t.Fatal("wrote into a folder others may write")
		}
		assertNoGrant(t, path)
	})
	t.Run("check refuses", func(t *testing.T) {
		path := grantDir(t)
		checked := ""
		err := writeRootGrant(path, sessionRule, func(p string) error {
			checked = p
			return errors.New("syntax error")
		})
		if err == nil {
			t.Fatal("wrote what the check refused")
		}
		if checked != tempGrantPath(path) || !strings.HasPrefix(filepath.Base(checked), ".") {
			t.Fatalf("checked %q, not the temporary file", checked)
		}
		assertNoGrant(t, path)
		if _, err := os.Lstat(checked); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("the temporary file was left")
		}
	})
	t.Run("link at the temporary name", func(t *testing.T) {
		path := grantDir(t)
		victim := filepath.Join(t.TempDir(), "victim")
		if err := os.WriteFile(victim, []byte("keep\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(victim, tempGrantPath(path)); err != nil {
			t.Fatal(err)
		}
		if err := writeRootGrant(path, sessionRule, nil); err != nil {
			t.Fatal(err)
		}
		assertGrant(t, path)
		if got, _ := os.ReadFile(victim); string(got) != "keep\n" {
			t.Fatalf("the link was followed: %q", got)
		}
	})
}

// Negative: a failed write while no grant holds leaves no file, and the
// answer is denied.
func TestRootGrantFailureIsDenied(t *testing.T) {
	_, sock, path, _, _ := rootRunner(t, true, proto.AccessGrantOnce)
	if err := os.Chmod(filepath.Dir(path), 0o777); err != nil {
		t.Fatal(err)
	}
	if got := askAccess(t, sock, []byte(rootLine)); got != "denied\n" {
		t.Fatalf("answer %q", got)
	}
	if err := os.Chmod(filepath.Dir(path), 0o750); err != nil {
		t.Fatal(err)
	}
	assertNoGrants(t, path)
}

func TestRootGrantContentIsTheSealChecksLine(t *testing.T) {
	if clean.RootGrantPath != "/etc/sudoers.d/aviary-run" || clean.RootGrantContent != sessionRule {
		t.Fatalf("path %q content %q", clean.RootGrantPath, clean.RootGrantContent)
	}
}

// Negative: a release after a once grant and a later session grant keeps
// the session file; only the run's end removes it.
func TestRootSessionAfterOnceSurvivesRelease(t *testing.T) {
	clock := &fakeClock{}
	path := grantDir(t)
	g := newRootGrants(Config{RootGrantPath: path, RootGrantAfter: clock.after, Log: func(string, ...any) {}})
	cmd, err := g.command([]string{"/bin/echo", "hi"})
	if err != nil {
		t.Fatal(err)
	}
	if err := g.grant(proto.AccessGrantOnce, cmd); err != nil {
		t.Fatal(err)
	}
	if err := g.grant(proto.AccessGrantSession, cmd); err != nil {
		t.Fatal(err)
	}
	g.release(nil)
	assertGrant(t, path)
	assertNoGrant(t, onceFile(path, 1))
	clock.fire(t)
	assertGrant(t, path)
	g.end()
	assertNoGrants(t, path)
	if err := g.grant(proto.AccessGrantSession, cmd); err == nil {
		t.Fatal("granted after the end")
	}
	assertNoGrants(t, path)
}
