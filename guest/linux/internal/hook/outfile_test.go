package hook

import (
	"encoding/json"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
	"unicode/utf8"
)

// TestMain points the output folder at a place that cannot be used, so the
// older tests of this package see today's cut. Tests of the saved
// output set outDir themselves.
func TestMain(m *testing.M) {
	base, err := os.MkdirTemp("", "hook-unusable")
	if err != nil {
		panic(err)
	}
	file := filepath.Join(base, "file")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		panic(err)
	}
	outDir = filepath.Join(file, "sub") // a child of a regular file
	// The form of the agent that has every hook; a test may take another one (useForm).
	FormFile = fixture("claude-code")
	code := m.Run()
	_ = os.RemoveAll(base)
	os.Exit(code)
}

// folder makes a fresh output folder for one test and points the hook at it.
func folder(t *testing.T) string {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "out")
	old := outDir
	outDir = dir
	t.Cleanup(func() { outDir = old })
	return dir
}

type bashAnswer struct {
	Stdout      string `json:"stdout"`
	Stderr      string `json:"stderr"`
	Interrupted bool   `json:"interrupted"`
	IsImage     bool   `json:"isImage"`
	Extra       any    `json:"extra"`
}

func runBash(t *testing.T, stdout, stderr string) (bashAnswer, bool) {
	t.Helper()
	out := runHook(t, hookInput(t, "Bash", map[string]any{
		"stdout": stdout, "stderr": stderr, "interrupted": false, "isImage": false, "extra": "keep",
	}))
	if len(out) == 0 {
		return bashAnswer{}, false
	}
	var a bashAnswer
	if err := json.Unmarshal(updated(t, out), &a); err != nil {
		t.Fatal(err)
	}
	return a, true
}

func savedPath(t *testing.T, notice string) string {
	t.Helper()
	const pre = "[Aviary saved the full output to "
	if !strings.HasPrefix(notice, pre) {
		t.Fatalf("notice %q", notice[:min(len(notice), 80)])
	}
	rest := notice[len(pre):]
	i := strings.Index(rest, ": ")
	if i < 0 {
		t.Fatalf("no path in %q", notice[:80])
	}
	return rest[:i]
}

func TestFourKiBPassesAndOneByteMoreIsSaved(t *testing.T) {
	dir := folder(t)
	if _, changed := runBash(t, strings.Repeat("a", SaveLimit-3), "bbb"); changed {
		t.Fatal("4 KiB was changed")
	}
	if _, err := os.Stat(dir); err == nil {
		t.Error("a folder was made for a short output")
	}
	// One byte over 4 KiB gains nothing (the replacement is as long): unchanged.
	if _, changed := runBash(t, strings.Repeat("a", SaveLimit-3), "bbbb"); changed {
		t.Fatal("4 KiB plus one byte was changed")
	}
	if _, err := os.Stat(dir); err == nil {
		t.Error("a folder was made for an output that gains nothing")
	}
	a, changed := runBash(t, strings.Repeat("a", 8000), "bbbb")
	if !changed {
		t.Fatal("8 KiB was not saved")
	}
	if a.Stderr != "" {
		t.Errorf("stderr %q", a.Stderr)
	}
	if a.Interrupted || a.IsImage || a.Extra != "keep" {
		t.Errorf("other fields changed: %+v", a)
	}
}

func TestSavedFileHoldsStdoutThenStderrWithModes(t *testing.T) {
	dir := folder(t)
	stdout := strings.Repeat("out line\n", 800)
	stderr := "error one\nerror two\n"
	a, changed := runBash(t, stdout, stderr)
	if !changed {
		t.Fatal("not saved")
	}
	path := savedPath(t, a.Stdout)
	if filepath.Dir(path) != dir || !strings.HasSuffix(path, ".log") {
		t.Errorf("path %q not in %q", path, dir)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if want := stdout + "--- stderr ---\n" + stderr; string(data) != want {
		t.Errorf("file holds %d bytes, want %d", len(data), len(want))
	}
	if fi, _ := os.Stat(path); fi.Mode().Perm() != 0o600 {
		t.Errorf("file mode %v", fi.Mode().Perm())
	}
	if fi, _ := os.Stat(dir); fi.Mode().Perm() != 0o700 {
		t.Errorf("folder mode %v", fi.Mode().Perm())
	}
	first := strings.SplitN(a.Stdout, "\n", 2)[0]
	wantFirst := "[Aviary saved the full output to " + path + ": " +
		strconv.Itoa(len(stdout)+len(stderr)) + " bytes, 802 lines. The start and the end follow.] The file holds stdout, then stderr."
	if first != wantFirst {
		t.Errorf("first line\n got %q\nwant %q", first, wantFirst)
	}
}

func TestStdoutOnlyNoticeHasNoStderrSentence(t *testing.T) {
	folder(t)
	stdout := strings.Repeat("x", 8000)
	a, changed := runBash(t, stdout, "")
	if !changed {
		t.Fatal("not saved")
	}
	first := strings.SplitN(a.Stdout, "\n", 2)[0]
	if !strings.HasSuffix(first, "The start and the end follow.]") || strings.Contains(first, "stderr") {
		t.Errorf("first line %q", first)
	}
	data, _ := os.ReadFile(savedPath(t, a.Stdout))
	if string(data) != stdout {
		t.Error("file differs from stdout")
	}
}

func TestReplacementHasHeadAndTailOnUTF8Boundaries(t *testing.T) {
	folder(t)
	// Three-byte characters, so the cut points fall inside a character.
	text := strings.Repeat("\u20ac", 3000) // 9000 bytes
	a, changed := runBash(t, text, "")
	if !changed {
		t.Fatal("not saved")
	}
	if !utf8.ValidString(a.Stdout) {
		t.Fatal("replacement is not valid UTF-8")
	}
	parts := strings.SplitN(a.Stdout, "\n", 2)
	body := parts[1]
	i := strings.Index(body, "\n[...]\n")
	if i < 0 {
		t.Fatalf("no [...] line in %q", body[:40])
	}
	head, tail := body[:i], body[i+len("\n[...]\n"):]
	if len(head) > HeadBytes || len(head) < HeadBytes-3 || !strings.HasPrefix(text, head) {
		t.Errorf("head %d bytes", len(head))
	}
	if len(tail) > TailBytes || len(tail) < TailBytes-3 || !strings.HasSuffix(text, tail) {
		t.Errorf("tail %d bytes", len(tail))
	}
}

// Security: the folder must be a real directory, owned by the caller, closed to
// others. Anything else is not used and today's cut applies.
func TestUnusableFolderFallsBackToTheCut(t *testing.T) {
	long := strings.Repeat("y", 50_000)
	check := func(t *testing.T, name string) {
		t.Helper()
		a, changed := runBash(t, long, "")
		if !changed {
			t.Fatalf("%s: nothing printed", name)
		}
		if strings.Contains(a.Stdout, "[Aviary saved") {
			t.Errorf("%s: output was saved", name)
		}
		checkCut(t, a.Stdout, long)
	}
	t.Run("link", func(t *testing.T) {
		base := t.TempDir()
		target := filepath.Join(base, "real")
		if err := os.Mkdir(target, 0o700); err != nil {
			t.Fatal(err)
		}
		link := filepath.Join(base, "out")
		if err := os.Symlink(target, link); err != nil {
			t.Fatal(err)
		}
		old := outDir
		outDir = link
		defer func() { outDir = old }()
		check(t, "link")
		if es, _ := os.ReadDir(target); len(es) != 0 {
			t.Error("a file was written through the link")
		}
	})
	t.Run("another owner", func(t *testing.T) {
		dir := folder(t)
		if err := os.Mkdir(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		old := callerUID
		callerUID = func() uint32 { return uint32(os.Getuid()) + 1 }
		defer func() { callerUID = old }()
		check(t, "owner")
		if es, _ := os.ReadDir(dir); len(es) != 0 {
			t.Error("a file was written")
		}
	})
	t.Run("mode 0777", func(t *testing.T) {
		dir := folder(t)
		if err := os.Mkdir(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(dir, 0o777); err != nil {
			t.Fatal(err)
		}
		check(t, "mode")
		if es, _ := os.ReadDir(dir); len(es) != 0 {
			t.Error("a file was written")
		}
	})
	t.Run("group readable 0750", func(t *testing.T) {
		dir := folder(t)
		if err := os.Mkdir(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(dir, 0o750); err != nil {
			t.Fatal(err)
		}
		check(t, "mode750")
	})
	t.Run("not writable", func(t *testing.T) {
		parent := t.TempDir()
		if err := os.Chmod(parent, 0o500); err != nil {
			t.Fatal(err)
		}
		defer func() { _ = os.Chmod(parent, 0o700) }()
		if os.Geteuid() == 0 {
			t.Skip("root ignores directory modes")
		}
		old := outDir
		outDir = filepath.Join(parent, "out")
		defer func() { outDir = old }()
		check(t, "unwritable")
	})
}

func TestOwnedByUsesTheFileOwner(t *testing.T) {
	fi, err := os.Lstat(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	me := uint32(os.Getuid())
	if !ownedBy(fi, me) || ownedBy(fi, me+1) {
		t.Error("ownedBy does not compare the owner")
	}
}

// Security: a file name that already exists, as a link or as a file, is never
// opened for writing.
func TestPreMadeFileNameIsNotFollowed(t *testing.T) {
	dir := folder(t)
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	victim := filepath.Join(t.TempDir(), "victim")
	if err := os.WriteFile(victim, []byte("precious"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(victim, filepath.Join(dir, "fixed.log")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "plain.log"), []byte("old"), 0o600); err != nil {
		t.Fatal(err)
	}
	old := newName
	defer func() { newName = old }()
	long := strings.Repeat("z", 50_000)
	for _, name := range []string{"fixed.log", "plain.log"} {
		newName = func() string { return name }
		a, changed := runBash(t, long, "")
		if !changed || strings.Contains(a.Stdout, "[Aviary saved") {
			t.Errorf("%s: expected the fallback cut", name)
		}
	}
	if b, _ := os.ReadFile(victim); string(b) != "precious" {
		t.Errorf("victim changed: %q", b)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "plain.log")); string(b) != "old" {
		t.Errorf("existing file changed: %q", b)
	}
}

// Security: a FIFO or a folder put at the output folder's path, or at a file
// name, is never opened or written; the hook neither blocks nor saves.
func TestFIFOOrFolderInPlaceIsNotUsed(t *testing.T) {
	long := strings.Repeat("q", 50_000)
	fallback := func(t *testing.T, name string) {
		t.Helper()
		done := make(chan struct{})
		var a bashAnswer
		var changed bool
		go func() { a, changed = runBash(t, long, ""); close(done) }()
		select {
		case <-done:
		case <-time.After(30 * time.Second):
			t.Fatalf("%s: the hook blocked", name)
		}
		if !changed || strings.Contains(a.Stdout, "[Aviary saved") {
			t.Errorf("%s: expected the fallback cut", name)
		}
	}
	t.Run("FIFO as the folder", func(t *testing.T) {
		dir := folder(t)
		if err := syscall.Mkfifo(dir, 0o600); err != nil {
			t.Fatal(err)
		}
		fallback(t, "fifo folder")
	})
	t.Run("FIFO and folder as file names", func(t *testing.T) {
		dir := folder(t)
		if err := os.Mkdir(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := syscall.Mkfifo(filepath.Join(dir, "pipe.log"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Mkdir(filepath.Join(dir, "sub.log"), 0o700); err != nil {
			t.Fatal(err)
		}
		old := newName
		defer func() { newName = old }()
		for _, name := range []string{"pipe.log", "sub.log"} {
			newName = func() string { return name }
			fallback(t, name)
		}
		if fi, err := os.Lstat(filepath.Join(dir, "pipe.log")); err != nil || fi.Mode()&os.ModeNamedPipe == 0 {
			t.Error("the FIFO was replaced")
		}
		if es, _ := os.ReadDir(filepath.Join(dir, "sub.log")); len(es) != 0 {
			t.Error("a file was written into the folder")
		}
	})
}

func TestDiskLimitRemovesTheOldestAndNothingOutside(t *testing.T) {
	dir := folder(t)
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(t.TempDir(), "outside.log")
	if err := os.WriteFile(outside, make([]byte, 100), 0o600); err != nil {
		t.Fatal(err)
	}
	// A link to a file outside, named like a log, must be left alone and not counted.
	if err := os.Symlink(outside, filepath.Join(dir, "0link.log")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "notes.txt"), make([]byte, 100), 0o600); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	for i, name := range []string{"a.log", "b.log", "c.log"} {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, make([]byte, 3000), 0o600); err != nil {
			t.Fatal(err)
		}
		// c is the oldest, then b, then a.
		mt := now.Add(-time.Duration(i+1) * time.Hour)
		if err := os.Chtimes(p, mt, mt); err != nil {
			t.Fatal(err)
		}
	}
	oldLimit := diskLimit
	diskLimit = 9000 + 100 + 8000 - 1 // 3 logs, notes.txt and the new 8000 are 1 byte too much
	defer func() { diskLimit = oldLimit }()
	a, changed := runBash(t, strings.Repeat("n", 8000), "")
	if !changed {
		t.Fatal("not saved")
	}
	exists := func(name string) bool { _, err := os.Lstat(filepath.Join(dir, name)); return err == nil }
	if exists("c.log") {
		t.Error("the oldest file was kept")
	}
	if !exists("a.log") || !exists("b.log") {
		t.Error("a newer file was removed")
	}
	if !exists("0link.log") || !exists("notes.txt") {
		t.Error("a link or a non-log file was removed")
	}
	if _, err := os.Stat(outside); err != nil {
		t.Error("a file outside the folder was removed")
	}
	if _, err := os.Stat(savedPath(t, a.Stdout)); err != nil {
		t.Error("new file missing")
	}
}

func TestOutputBiggerThanTheLimitFallsBack(t *testing.T) {
	folder(t)
	oldLimit := diskLimit
	diskLimit = 1000
	defer func() { diskLimit = oldLimit }()
	a, changed := runBash(t, strings.Repeat("q", 50_000), "")
	if !changed || strings.Contains(a.Stdout, "[Aviary saved") {
		t.Error("expected the fallback cut")
	}
}

func TestMCPOutputKeepsTodaysRule(t *testing.T) {
	folder(t)
	mid := strings.Repeat("m", 10_000) // over the Bash save limit, under the cut limit
	if out := runHook(t, hookInput(t, "mcp__srv__tool", mid)); len(out) != 0 {
		t.Errorf("printed %q", out[:40])
	}
}

// The Agent response shape is the one recorded from a real run (Claude Code
// 2.1.332): an object with "content", a list of text blocks.
const agentReportInput = `{"session_id":"s","hook_event_name":"PostToolUse","tool_name":"Agent",` +
	`"tool_input":{"subagent_type":"keeper","prompt":"p"},"tool_response":{"status":"completed",` +
	`"agentId":"a1","agentType":"keeper","content":[{"type":"text","text":%q}],` +
	`"totalTokens":2972,"canContinueAgent":true},"tool_use_id":"t","duration_ms":843}`

func agentRun(t *testing.T, text string) []byte {
	t.Helper()
	return runHook(t, []byte(strings.Replace(agentReportInput, "%q", mustQuote(text), 1)))
}

func mustQuote(s string) string { return string(mustString(s)) }

func TestAgentReportIsSavedAndShortOneIsNot(t *testing.T) {
	dir := folder(t)
	if out := agentRun(t, "OK"); len(out) != 0 {
		t.Fatalf("a short report printed %q", out)
	}
	report := strings.Repeat("finding\n", 1000)
	out := agentRun(t, report)
	var got struct {
		Status           string `json:"status"`
		AgentID          string `json:"agentId"`
		TotalTokens      int    `json:"totalTokens"`
		CanContinueAgent bool   `json:"canContinueAgent"`
		Content          []struct{ Type, Text string }
	}
	if err := json.Unmarshal(updated(t, out), &got); err != nil {
		t.Fatal(err)
	}
	if got.Status != "completed" || got.AgentID != "a1" || got.TotalTokens != 2972 || !got.CanContinueAgent {
		t.Errorf("other fields changed: %+v", got)
	}
	if len(got.Content) != 1 || got.Content[0].Type != "text" {
		t.Fatalf("content %+v", got.Content)
	}
	text := got.Content[0].Text
	if !strings.HasPrefix(text, report[:ReportBytes]) || !strings.Contains(text, "[Aviary saved the full report to "+dir) {
		t.Errorf("replacement %q", text[len(text)-120:])
	}
	es, _ := os.ReadDir(dir)
	if len(es) != 1 {
		t.Fatalf("%d files", len(es))
	}
	if b, _ := os.ReadFile(filepath.Join(dir, es[0].Name())); string(b) != report {
		t.Error("file does not hold the whole report")
	}
}

func TestAgentReportWithoutAFileIsLeftAlone(t *testing.T) {
	// outDir is unusable here (TestMain).
	if out := agentRun(t, strings.Repeat("r", 20_000)); len(out) != 0 {
		t.Errorf("printed %d bytes", len(out))
	}
}

func TestOutfileImportsNoNetworkPackage(t *testing.T) {
	f, err := parser.ParseFile(token.NewFileSet(), "outfile.go", nil, parser.ImportsOnly)
	if err != nil {
		t.Fatal(err)
	}
	for _, imp := range f.Imports {
		if strings.HasPrefix(imp.Path.Value, `"net`) || strings.Contains(imp.Path.Value, "os/exec") {
			t.Errorf("outfile.go imports %s", imp.Path.Value)
		}
	}
}

// Replacement must be at least MinGain smaller than the original, for Bash.
func TestBashGainBoundary(t *testing.T) {
	dir := folder(t)
	old := newName
	newName = func() string { return "fixed.log" }
	defer func() { newName = old }()
	a, changed := runBash(t, strings.Repeat("x", 8000), "")
	if !changed {
		t.Fatal("not saved")
	}
	l := len(a.Stdout)
	_ = os.Remove(filepath.Join(dir, "fixed.log"))
	if _, changed := runBash(t, strings.Repeat("x", l+MinGain-1), ""); changed {
		t.Error("saved with a gain under MinGain")
	}
	if es, _ := os.ReadDir(dir); len(es) != 0 {
		t.Error("a file was written for a replacement that gains too little")
	}
	if _, changed := runBash(t, strings.Repeat("x", l+MinGain), ""); !changed {
		t.Error("not saved with a gain of MinGain")
	}
}

func TestAgentGainBoundary(t *testing.T) {
	dir := folder(t)
	old := newName
	newName = func() string { return "fixed.log" }
	defer func() { newName = old }()
	textOf := func(out []byte) string {
		var got struct{ Content []struct{ Text string } }
		if err := json.Unmarshal(updated(t, out), &got); err != nil {
			t.Fatal(err)
		}
		return got.Content[0].Text
	}
	l := len(textOf(agentRun(t, strings.Repeat("x", 8000))))
	_ = os.Remove(filepath.Join(dir, "fixed.log"))
	if out := agentRun(t, strings.Repeat("x", l+MinGain-1)); len(out) != 0 {
		t.Error("saved with a gain under MinGain")
	}
	if es, _ := os.ReadDir(dir); len(es) != 0 {
		t.Error("a file was written for a replacement that gains too little")
	}
	if out := agentRun(t, strings.Repeat("x", l+MinGain)); len(out) == 0 {
		t.Error("not saved with a gain of MinGain")
	}
}

func TestFileModeIs0600UnderUmaskZero(t *testing.T) {
	folder(t)
	old := syscall.Umask(0)
	defer syscall.Umask(old)
	a, changed := runBash(t, strings.Repeat("u", 8000), "")
	if !changed {
		t.Fatal("not saved")
	}
	fi, err := os.Stat(savedPath(t, a.Stdout))
	if err != nil {
		t.Fatal(err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Errorf("mode %v", fi.Mode().Perm())
	}
}

// Every regular file counts toward the limit, but only *.log files are removed.
func TestDiskLimitCountsEveryRegularFile(t *testing.T) {
	dir := folder(t)
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	data := filepath.Join(dir, "data.bin")
	if err := os.WriteFile(data, make([]byte, 10000), 0o600); err != nil {
		t.Fatal(err)
	}
	oldLimit := diskLimit
	diskLimit = 12000
	defer func() { diskLimit = oldLimit }()
	long := strings.Repeat("c", 50_000)
	a, changed := runBash(t, long, "")
	if !changed || strings.Contains(a.Stdout, "[Aviary saved") {
		t.Error("expected the fallback cut")
	}
	if _, err := os.Stat(data); err != nil {
		t.Error("a non-log file was removed")
	}
	if es, _ := os.ReadDir(dir); len(es) != 1 {
		t.Errorf("%d files in the folder", len(es))
	}
}

func TestAgentResponseWithoutContentPrintsNothing(t *testing.T) {
	folder(t)
	in := []byte(`{"hook_event_name":"PostToolUse","tool_name":"Agent","tool_input":{"subagent_type":"reader"},` +
		`"tool_response":{"isAsync":true,"status":"async_launched","agentId":"a1","description":"` + strings.Repeat("d", 9000) + `"},"tool_use_id":"t"}`)
	if out := runHook(t, in); len(out) != 0 {
		t.Errorf("printed %q", out[:min(len(out), 60)])
	}
}

// persistedAnswer runs the hook on a large output: Claude Code gives the hook only its start and
// keeps the whole in the file at path.
func persistedAnswer(t *testing.T, path, stdout, stderr string, size int) (map[string]json.RawMessage, bool) {
	t.Helper()
	out := runHook(t, hookInput(t, "Bash", map[string]any{
		"stdout": stdout, "stderr": stderr, "interrupted": false, "isImage": false,
		"persistedOutputPath": path, "persistedOutputSize": size,
	}))
	if len(out) == 0 {
		return nil, false
	}
	var a map[string]json.RawMessage
	if err := json.Unmarshal(updated(t, out), &a); err != nil {
		t.Fatal(err)
	}
	return a, true
}

func TestLargeOutputIsSavedFromTheCompleteFile(t *testing.T) {
	for _, stderr := range []string{"", "a warning\n"} {
		folder(t)
		full := strings.Repeat("a line of a long output\n", 2000) + "the last line\n"
		p := filepath.Join(t.TempDir(), "tool-output.txt")
		if err := os.WriteFile(p, []byte(full), 0o600); err != nil {
			t.Fatal(err)
		}
		a, changed := persistedAnswer(t, p, full[:30000], stderr, len(full))
		if !changed {
			t.Fatal("not saved")
		}
		for _, key := range []string{"persistedOutputPath", "persistedOutputSize"} {
			if _, there := a[key]; there {
				t.Errorf("%s is still in the answer", key)
			}
		}
		text, _ := str(a["stdout"])
		want := full
		if stderr != "" {
			want += "--- stderr ---\n" + stderr
		}
		// With no stderr, Claude Code's own file is named and no copy is made.
		path := p
		if stderr != "" {
			path = savedPath(t, text)
		} else if !strings.HasPrefix(text, "[The full output is in "+p+": ") {
			t.Errorf("the notice does not name the file: %q", text[:200])
		} else if names, _ := os.ReadDir(outDir); len(names) != 0 {
			t.Errorf("%d copies were written", len(names))
		}
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		if stderr == "" {
			want = full
		}
		if string(data) != want {
			t.Errorf("the file holds %d bytes, want %d", len(data), len(want))
		}
		if !strings.Contains(text, strconv.Itoa(len(full)+len(stderr))+" bytes") ||
			!strings.Contains(text, "the last line") {
			t.Errorf("the notice or the end is wrong: %q", text[:200])
		}
	}
}

// A large output whose complete file cannot be read is left as it came: a notice that names a
// partial file as the full output would be false.
func TestLargeOutputWithoutItsCompleteFileIsLeftAlone(t *testing.T) {
	dir := folder(t)
	base := t.TempDir()
	start := strings.Repeat("x", 30000)
	whole := filepath.Join(base, "whole")
	if err := os.WriteFile(whole, []byte(start+start), 0o600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(base, "link")
	if err := os.Symlink(whole, link); err != nil {
		t.Fatal(err)
	}
	big := filepath.Join(base, "big")
	if err := os.WriteFile(big, make([]byte, PersistedBytes+1), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{filepath.Join(base, "missing"), "relative", "", link, big, base} {
		if _, changed := persistedAnswer(t, p, start, "", 60000); changed {
			t.Errorf("%q: the response was changed", p)
		}
	}
	if names, _ := os.ReadDir(dir); len(names) != 0 {
		t.Errorf("%d files were written", len(names))
	}
}

// A part of an output is never saved, cut or called the full output.
func TestPartOfAnOutputIsLeftAlone(t *testing.T) {
	dir := folder(t)
	long := strings.Repeat("x", TextLimit+1)
	for name, mark := range map[string]any{"interrupted": true, "backgroundTaskId": "b1"} {
		response := map[string]any{"stdout": long, "stderr": "", "interrupted": false}
		response[name] = mark
		if out := runHook(t, hookInput(t, "Bash", response)); len(out) != 0 {
			t.Errorf("%s: the response was changed", name)
		}
	}
	if names, _ := os.ReadDir(dir); len(names) != 0 {
		t.Errorf("%d files were written", len(names))
	}
	for _, id := range []any{nil, ""} {
		response := map[string]any{"stdout": long, "stderr": "", "interrupted": false, "backgroundTaskId": id}
		if out := runHook(t, hookInput(t, "Bash", response)); len(out) == 0 {
			t.Errorf("backgroundTaskId %#v: not saved", id)
		}
	}
}
