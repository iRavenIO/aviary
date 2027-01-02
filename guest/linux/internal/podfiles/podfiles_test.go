//go:build unix

package podfiles

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"

	"github.com/iRavenIO/aviary/go/files/patch"
	"github.com/iRavenIO/aviary/go/link"
)

// realDir is a new folder without a link on the way, which a Mac has in its temporary paths.
func realDir(t testing.TB) string {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return dir
}

func write(t testing.TB, path, content string, mode os.FileMode) {
	t.Helper()
	if err := errors.Join(os.MkdirAll(filepath.Dir(path), 0o755), os.WriteFile(path, []byte(content), mode), os.Chmod(path, mode)); err != nil {
		t.Fatal(err)
	}
}

func symlink(t testing.TB, target, path string) {
	t.Helper()
	if err := os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
}

func message(t testing.TB, w io.Writer, m link.Message) {
	t.Helper()
	if err := link.WriteMessage(w, m); err != nil {
		t.Fatal(err)
	}
}

// ask gives a request to Serve and reads the answer.
func ask(t testing.TB, m link.Message, files []byte) []byte {
	t.Helper()
	var in, out bytes.Buffer
	message(t, &in, m)
	in.Write(files)
	serve(&in, &out, nil, false)
	return out.Bytes()
}

// failure gives the code of a Failed at the end of an answer, or "".
func failure(t testing.TB, answer []byte) string {
	t.Helper()
	r := bytes.NewReader(answer)
	for {
		m, err := link.ReadMessage(r, link.FilesChannel, link.GuestSide)
		if err != nil {
			return ""
		}
		if f, is := m.(link.Failed); is {
			return f.Code
		}
	}
}

type one struct {
	link.Entry
	content string
}

func pack(t testing.TB, all ...one) []byte {
	t.Helper()
	tree := link.NewTree(0)
	content := map[string]string{}
	for _, o := range all {
		if o.Kind == link.FileEntry {
			o.Size = int64(len(o.content))
		}
		if err := tree.Add(o.Entry); err != nil {
			t.Fatal(err)
		}
		content[o.Path] = o.content
	}
	var b bytes.Buffer
	if err := link.SendFiles(&b, tree, func(e link.Entry) (io.ReadCloser, error) {
		return io.NopCloser(strings.NewReader(content[e.Path])), nil
	}); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func file(path, content string) one {
	return one{link.Entry{Path: path, Kind: link.FileEntry}, content}
}

// unpack reads files: each path with its kind, mode and content, and the notes.
func unpack(b []byte) (got map[string]string, notes []string, err error) {
	got = map[string]string{}
	err = link.ReadFiles(bytes.NewReader(b), link.GuestSide, 0, func(t *link.Tree) error {
		for _, e := range t.Entries {
			got[e.Path] = e.Kind + " " + e.Target
		}
		for _, n := range t.Notes {
			notes = append(notes, n.Path)
		}
		return nil
	}, func(e link.Entry, r io.Reader) error {
		b, err := io.ReadAll(r)
		got[e.Path] = fmt.Sprintf("file %v %s", e.Executable, b)
		return err
	})
	return got, notes, err
}

func names(t testing.TB, dir string) []string {
	t.Helper()
	var all []string
	if err := filepath.WalkDir(dir, func(p string, _ os.DirEntry, err error) error {
		if p != dir {
			rel, _ := filepath.Rel(dir, p)
			all = append(all, rel)
		}
		return err
	}); err != nil {
		t.Fatal(err)
	}
	return all
}

func TestPutAndGet(t *testing.T) {
	dir := realDir(t)
	work := filepath.Join(dir, "new", "work")
	run := file("bin/run", "#!/bin/sh\n")
	run.Executable = true
	files := pack(t, one{Entry: link.Entry{Path: "empty", Kind: link.FolderEntry}}, file("a", "one"), run,
		one{Entry: link.Entry{Path: "bin/l", Kind: link.LinkEntry, Target: "../a"}})
	answer := ask(t, link.Put{Path: work}, files)
	if m, err := link.ReadMessage(bytes.NewReader(answer), link.FilesChannel, link.GuestSide); m != (link.Done{}) {
		t.Fatalf("%+v, %v", m, err)
	}
	if got := names(t, work); !slices.Equal(got, []string{"a", "bin", "bin/l", "bin/run", "empty"}) {
		t.Errorf("there is %v", got)
	}
	// A second one replaces a file and a link, and leaves the rest.
	if code := failure(t, ask(t, link.Put{Path: work}, pack(t, file("a", "two"), file("bin/l", "no link")))); code != "" {
		t.Fatal(code)
	}
	got, notes, err := unpack(ask(t, link.Get{Path: work}, nil))
	want := map[string]string{
		"a": "file false two", "bin": "folder ", "bin/l": "file false no link", "bin/run": "file true #!/bin/sh\n", "empty": "folder ",
	}
	if err != nil || len(notes) != 0 || fmt.Sprint(got) != fmt.Sprint(want) {
		t.Errorf("got %v, %v, %v", got, notes, err)
	}
	if got, _, err := unpack(ask(t, link.Get{Path: work + "/a"}, nil)); err != nil || fmt.Sprint(got) != "map[a:file false two]" {
		t.Errorf("one file: %v, %v", got, err)
	}
	if code := failure(t, ask(t, link.Get{Path: work, MaxBytes: 5}, nil)); code != link.FailedTooLarge {
		t.Errorf("above the limit: %q", code)
	}
	if code := failure(t, ask(t, link.Get{Path: work + "/none"}, nil)); code != link.FailedNotFound {
		t.Errorf("nothing there: %q", code)
	}
}

// The program made links and other things in the way. Nothing outside its folder may change or be read.
func TestLinksOfTheProgramLeadNowhere(t *testing.T) {
	dir := realDir(t)
	work, outside := filepath.Join(dir, "work"), filepath.Join(dir, "outside")
	write(t, filepath.Join(outside, "secret"), "secret", 0o600)
	write(t, filepath.Join(work, "plain"), "plain", 0o644)
	symlink(t, outside, filepath.Join(work, "d"))
	symlink(t, filepath.Join(outside, "secret"), filepath.Join(work, "f"))
	symlink(t, "../outside", filepath.Join(work, "up"))
	symlink(t, work, filepath.Join(dir, "way"))

	for name, c := range map[string]struct {
		path  string
		files []one
	}{
		"below a link":            {work, []one{file("d/new", "x")}},
		"deep below a link":       {work, []one{file("d/a/b", "x")}},
		"below a relative link":   {work, []one{file("up/new", "x")}},
		"the folder is a link":    {filepath.Join(work, "d"), []one{file("new", "x")}},
		"a link on the way":       {filepath.Join(dir, "way"), []one{file("new", "x")}},
		"a file as a folder":      {work, []one{file("plain/x", "x")}},
		"a file for a folder":     {dir, []one{file("work", "x")}},
		"one good and one behind": {work, []one{file("good", "x"), file("d/new", "x")}},
	} {
		if code := failure(t, ask(t, link.Put{Path: c.path}, pack(t, c.files...))); code != link.FailedRefused {
			t.Errorf("%s: %q", name, code)
		}
	}
	// A link itself is replaced and not followed.
	if code := failure(t, ask(t, link.Put{Path: work}, pack(t, file("f", "mine")))); code != "" {
		t.Error(code)
	}
	if b, err := os.ReadFile(filepath.Join(outside, "secret")); string(b) != "secret" {
		t.Errorf("the file outside has %q, %v", b, err)
	}
	if got := names(t, outside); !slices.Equal(got, []string{"secret"}) {
		t.Errorf("outside is %v", got)
	}
	if got := names(t, work); !slices.Equal(got, []string{"d", "f", "plain", "up"}) {
		t.Errorf("left in the folder: %v", got)
	}

	for _, path := range []string{work + "/d", work + "/d/secret", dir + "/way/plain", "/"} {
		if answer := ask(t, link.Get{Path: path}, nil); failure(t, answer) != link.FailedRefused || bytes.Contains(answer, []byte("secret")) {
			t.Errorf("get %s: %q", path, answer)
		}
	}
	if err := syscall.Mkfifo(filepath.Join(work, "pipe"), 0o644); err != nil {
		t.Fatal(err)
	}
	write(t, filepath.Join(work, "closed"), "x", 0)
	got, notes, err := unpack(ask(t, link.Get{Path: work}, nil))
	if err != nil || fmt.Sprint(got) != "map[f:file false mine plain:file false plain]" {
		t.Errorf("got %v, %v", got, err)
	}
	if os.Geteuid() != 0 && !slices.Equal(notes, []string{"closed", "d", "pipe", "up"}) {
		t.Errorf("notes %v", notes)
	}
}

// A file that becomes a link or a pipe after it was listed is not read.
func TestAFileThatIsReplacedMeanwhile(t *testing.T) {
	dir := realDir(t)
	write(t, filepath.Join(dir, "secret"), "x", 0o600)
	work := filepath.Join(dir, "work")
	if err := os.Mkdir(work, 0o755); err != nil {
		t.Fatal(err)
	}
	symlink(t, "../secret", filepath.Join(work, "a"))
	if err := syscall.Mkfifo(filepath.Join(work, "b"), 0o644); err != nil {
		t.Fatal(err)
	}
	root, err := openFolder(work, false)
	if err != nil {
		t.Fatal(err)
	}
	defer root.close()
	for _, name := range []string{"a", "b", "gone"} {
		if _, err := root.openFile(name); !errors.Is(err, link.ErrChanged) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestAPutThatBreaksLeavesNothing(t *testing.T) {
	work := filepath.Join(realDir(t), "work")
	write(t, filepath.Join(work, "a"), "old", 0o644)
	files := pack(t, file("a", "new"), file("b", strings.Repeat("x", 300000)))
	wrong := bytes.Clone(files)
	wrong[len(wrong)-300] ^= 1 // in the bytes of b
	for name, b := range map[string][]byte{"cut": files[:len(files)-10], "early": files[:70], "wrong": wrong, "nothing": nil} {
		if code := failure(t, ask(t, link.Put{Path: work}, b)); code != link.FailedRefused {
			t.Errorf("%s: %q", name, code)
		}
		if b, _ := os.ReadFile(filepath.Join(work, "a")); string(b) != "old" || len(names(t, work)) != 1 {
			t.Errorf("%s: a is %q, and there is %v", name, b, names(t, work))
		}
	}
	gone := pack(t, one{Entry: link.Entry{Path: "a", Kind: link.DeletedEntry}})
	if code := failure(t, ask(t, link.Put{Path: work}, gone)); code != link.FailedRefused || len(names(t, work)) != 1 {
		t.Errorf("a deleted path: %q", code)
	}
}

func scan(t testing.TB, dir string) io.Reader {
	t.Helper()
	return bytes.NewReader(ask(t, link.Get{Path: dir, WithoutGit: true}, nil))
}

func newBase(t testing.TB, work string) *Base {
	t.Helper()
	b, err := NewBase(work, realDir(t), scan(t, work))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func result(t testing.TB, b *Base, m link.Result) ([]byte, error) {
	t.Helper()
	var out bytes.Buffer
	err := b.Result(context.Background(), m, scan(t, b.Path), &out)
	return out.Bytes(), err
}

func gitHere(t testing.TB, dir string, args ...string) (string, error) {
	t.Helper()
	cmd := exec.Command(gitProgram, args...)
	cmd.Dir = dir
	cmd.Env = []string{
		"PATH=/usr/bin:/bin", "HOME=/nonexistent", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null",
		"GIT_AUTHOR_NAME=a", "GIT_AUTHOR_EMAIL=a@example.com", "GIT_COMMITTER_NAME=a", "GIT_COMMITTER_EMAIL=a@example.com",
		"GIT_CEILING_DIRECTORIES=" + filepath.Dir(dir),
	}
	out, err := cmd.CombinedOutput()
	return strings.TrimSpace(string(out)), err
}

func copyTree(t testing.TB, from, to string) {
	t.Helper()
	if out, err := exec.Command("cp", "-Rp", from, to).CombinedOutput(); err != nil {
		t.Fatalf("%v %s", err, out)
	}
}

// The patch, applied by git to the tree as it was, gives the tree as it is.
func TestThePatchMakesTheTree(t *testing.T) {
	dir := realDir(t)
	work, before := filepath.Join(dir, "work"), filepath.Join(dir, "before")
	numbers := func(change map[int]string) string {
		var b strings.Builder
		for i := range 60 {
			if c, there := change[i]; there {
				b.WriteString(c)
				continue
			}
			fmt.Fprintf(&b, "line %d\n", i)
		}
		return b.String()
	}
	random := make([]byte, 70000)
	for i := range random {
		random[i] = byte(rand.Uint32()) //nolint:gosec // any bytes do
	}
	write(t, work+"/same", "same", 0o644)
	write(t, work+"/text", numbers(nil), 0o644)
	write(t, work+"/noend", "a\nb", 0o644)
	write(t, work+"/getsend", "a\nb", 0o644)
	write(t, work+"/crlf", "a\r\nb\r\n", 0o644)
	write(t, work+"/mode", "#!/bin/sh\n", 0o644)
	write(t, work+"/modeandtext", "a\n", 0o755)
	write(t, work+"/gone", "gone\n", 0o644)
	write(t, work+"/gonebinary", "\x00gone", 0o644)
	write(t, work+"/goneempty", "", 0o644)
	write(t, work+"/binary", "\x00\x01\x02", 0o644)
	write(t, work+"/tofolder", "x\n", 0o644)
	write(t, work+"/tofile/a", "x\n", 0o644)
	write(t, work+"/tolink", "x\n", 0o644)
	symlink(t, "same", work+"/link")
	symlink(t, "same", work+"/fromlink")
	symlink(t, "same", work+"/gonelink")
	copyTree(t, work, before)
	b := newBase(t, work)

	write(t, work+"/text", numbers(map[int]string{0: "", 20: "changed\n", 22: "one\ntwo\n", 59: "last"}), 0o644)
	write(t, work+"/noend", "a\nc", 0o644)
	write(t, work+"/getsend", "a\nb\n", 0o644)
	write(t, work+"/crlf", "a\r\nc\r\n", 0o644)
	write(t, work+"/mode", "#!/bin/sh\n", 0o755)
	write(t, work+"/modeandtext", "b\n", 0o644)
	write(t, work+"/binary", string(random), 0o755)
	write(t, work+"/new/a b", "new\n", 0o644)
	write(t, work+"/new/ü \"q\"\\\t\n", "new\n", 0o644)
	write(t, work+"/newempty", "", 0o644)
	write(t, work+"/newbinary", "\x00", 0o644)
	for _, name := range []string{"gone", "gonebinary", "goneempty", "gonelink", "tofolder", "tofile", "tolink", "link", "fromlink"} {
		if err := os.RemoveAll(filepath.Join(work, name)); err != nil {
			t.Fatal(err)
		}
	}
	write(t, work+"/tofolder/b", "y\n", 0o644)
	write(t, work+"/tofile", "y\n", 0o644)
	write(t, work+"/fromlink", "y\n", 0o644)
	symlink(t, "same", work+"/tolink")
	symlink(t, "text", work+"/link")

	answer, err := result(t, b, link.Result{Form: link.PatchForm})
	if err != nil {
		t.Fatal(err)
	}
	got, _, err := unpack(answer)
	if err != nil || len(got) != 1 {
		t.Fatalf("%d files, %v", len(got), err)
	}
	patch := filepath.Join(dir, link.PatchName)
	write(t, patch, strings.TrimPrefix(got[link.PatchName], "file false "), 0o644)
	if out, err := gitHere(t, before, "apply", "--whitespace=nowarn", patch); err != nil {
		t.Fatalf("git does not take it: %s", out)
	}
	if out, err := exec.Command("diff", "-r", before, work).CombinedOutput(); err != nil {
		t.Errorf("the trees differ: %s", out)
	}
	for _, name := range []string{"mode", "modeandtext", "binary", "link", "tolink", "fromlink"} {
		a, errA := os.Lstat(filepath.Join(before, name))
		c, errC := os.Lstat(filepath.Join(work, name))
		if errA != nil || errC != nil || a.Mode() != c.Mode() {
			t.Errorf("%s: %v and %v", name, a.Mode(), c.Mode())
		}
	}
	if strings.Contains(got[link.PatchName], "a/same") {
		t.Error("a file that did not change is in the patch")
	}
}

// Random texts, against git as the judge of the form and of the content.
func TestPatchesOfRandomTexts(t *testing.T) {
	dir := realDir(t)
	r := rand.New(rand.NewPCG(1, 2)) //nolint:gosec // the same in each run
	text := func(lines []string) string { return strings.Join(lines, "\n") }
	work, before := filepath.Join(dir, "work"), filepath.Join(dir, "before")
	next := map[string]string{}
	for i := range 150 {
		var a []string
		for range r.IntN(40) {
			a = append(a, string(rune('a'+r.IntN(4))))
		}
		c := slices.Clone(a)
		for range r.IntN(8) {
			at := r.IntN(len(c) + 1)
			if r.IntN(2) == 0 || at == len(c) {
				c = slices.Insert(c, at, string(rune('a'+r.IntN(5))))
			} else {
				c = slices.Delete(c, at, at+1)
			}
		}
		name := fmt.Sprintf("%s/%d", work, i)
		write(t, name, text(a), 0o644)
		next[name] = text(c)
	}
	copyTree(t, work, before)
	b := newBase(t, work)
	for name, content := range next {
		write(t, name, content, 0o644)
	}
	answer, err := result(t, b, link.Result{Form: link.PatchForm})
	if err != nil {
		t.Fatal(err)
	}
	got, _, err := unpack(answer)
	if err != nil {
		t.Fatal(err)
	}
	patch := filepath.Join(dir, "p")
	write(t, patch, strings.TrimPrefix(got[link.PatchName], "file false "), 0o644)
	if out, err := gitHere(t, before, "apply", "--whitespace=nowarn", patch); err != nil {
		t.Fatalf("git does not take it: %s", out)
	}
	if out, err := exec.Command("diff", "-r", before, work).CombinedOutput(); err != nil {
		t.Errorf("the trees differ: %s", out)
	}
}

func TestTheChanges(t *testing.T) {
	work := filepath.Join(realDir(t), "work")
	write(t, work+"/same", "same", 0o644)
	write(t, work+"/differs", "0123456789", 0o644)
	write(t, work+"/old/gone", "x", 0o644)
	write(t, work+"/hidden/x", "x", 0o644)
	b := newBase(t, work)
	write(t, work+"/differs", "01234567x9", 0o644)
	write(t, work+"/same", "same", 0o644) // another time and the same content
	if err := errors.Join(os.RemoveAll(work+"/old"), os.Mkdir(work+"/new", 0o755), os.Chmod(work+"/hidden", 0)); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.Chmod(work+"/hidden", 0o755) }()
	answer, err := result(t, b, link.Result{Form: link.ChangesForm})
	if err != nil {
		t.Fatal(err)
	}
	got, notes, err := unpack(answer)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"differs": "file false 01234567x9", "new": "folder ", "old": "deleted ", "old/gone": "deleted "}
	if os.Geteuid() != 0 && (fmt.Sprint(got) != fmt.Sprint(want) || !slices.Equal(notes, []string{"hidden"})) {
		// What is in a folder that cannot be read is not said to be deleted.
		t.Errorf("got %v, notes %v", got, notes)
	}
	for _, form := range []string{link.ChangesForm, link.PatchForm} {
		if _, err := result(t, b, link.Result{Form: form, MaxBytes: 5}); !errors.Is(err, link.ErrTooLarge) {
			t.Errorf("%s above the limit: %v", form, err)
		}
	}
	if left := names(t, b.dir); slices.ContainsFunc(left, func(n string) bool { return strings.Contains(n, "result") }) {
		t.Errorf("a result left %v", left)
	}
}

// The program writes a new history, a configuration that starts programs, and attributes that hide a file.
// None of it is run, and the result is the same as without it.
func TestTheProgramRewritesGit(t *testing.T) {
	dir := realDir(t)
	work, trap := filepath.Join(dir, "work"), filepath.Join(dir, "trap")
	write(t, work+"/a", "one\n", 0o644)
	b := newBase(t, work)
	write(t, work+"/a", "two\n", 0o644)
	run := "touch " + trap
	write(t, work+"/.git/HEAD", "ref: refs/heads/main\n", 0o644)
	write(t, work+"/.git/config", "[core]\nfsmonitor = "+run+"\npager = "+run+"\n[diff]\nexternal = "+run+
		"\n[diff \"x\"]\ntextconv = "+run+"\n[filter \"x\"]\nclean = "+run+"\n", 0o644)
	write(t, work+"/.gitattributes", "* filter=x diff=x -text\n", 0o644)
	write(t, work+"/sub/.GIT/hidden", "x", 0o644)
	for _, form := range []string{link.PatchForm, link.ChangesForm} {
		answer, err := result(t, b, link.Result{Form: form})
		if err != nil {
			t.Fatal(err)
		}
		got, _, err := unpack(answer)
		if err != nil {
			t.Fatal(err)
		}
		if form == link.PatchForm && !strings.Contains(got[link.PatchName], "-one\n+two\n") {
			t.Errorf("the change is not there: %v", got)
		}
		if form == link.ChangesForm && (got["a"] != "file false two\n" || got[".gitattributes"] == "" || len(got) != 3) {
			t.Errorf("changes: %v", got)
		}
		if strings.Contains(strings.ToLower(fmt.Sprint(got)), ".git/") {
			t.Errorf("%s holds a .git folder: %v", form, got)
		}
	}
	if _, err := os.Lstat(trap); !os.IsNotExist(err) {
		t.Error("a program of the configuration was run")
	}
}

// A name that git refuses would make the whole patch useless. It is left out and named, and the rest arrives.
func TestNamesThatGitDoesNotTake(t *testing.T) {
	dir := realDir(t)
	work, before := filepath.Join(dir, "work"), filepath.Join(dir, "before")
	write(t, work+"/a", "one\n", 0o644)
	copyTree(t, work, before)
	b := newBase(t, work)
	write(t, work+"/a", "two\n", 0o644)
	refused := []string{".g\u200cit", ".git.", "git~1/x", `d\.git`, ".git:x"}
	for _, name := range refused {
		write(t, filepath.Join(work, name), "x\n", 0o644)
	}
	symlink(t, "a", work+"/.gitmodules")
	symlink(t, ".git/config", work+"/into")
	refused = append(refused, ".gitmodules", "into")
	for _, form := range []string{link.PatchForm, link.ChangesForm} {
		answer, err := result(t, b, link.Result{Form: form})
		if err != nil {
			t.Fatal(err)
		}
		got, notes, err := unpack(answer)
		if err != nil {
			t.Fatal(err)
		}
		for _, name := range refused {
			if _, there := got[name]; there || !slices.Contains(notes, link.NewNote(name, "").Path) {
				t.Errorf("%s: %q is in it: %v; the notes are %q", form, name, there, notes)
			}
		}
		if form == link.ChangesForm {
			if got["a"] != "file false two\n" {
				t.Errorf("the change is lost: %v", got)
			}
			continue
		}
		patch := filepath.Join(dir, "p")
		write(t, patch, strings.TrimPrefix(got[link.PatchName], "file false "), 0o644)
		if out, err := gitHere(t, before, "apply", patch); err != nil {
			t.Errorf("git does not take it: %s", out)
		}
		if b, _ := os.ReadFile(before + "/a"); string(b) != "two\n" {
			t.Errorf("a is %q", b)
		}
	}
}

// A Mac would write both into one file. Made from lists, since the Mac of the test cannot hold both either.
func TestPathsThatDifferInCaseOnly(t *testing.T) {
	entry := func(path string) patch.Change { return patch.Change{Now: link.Entry{Path: path, Kind: link.FileEntry}} }
	all := []patch.Change{entry("a/File"), entry("a/file"), entry("b")}
	kept, notes := nameable(slices.Clone(all), nil, link.ChangesForm)
	if len(kept) != 2 || len(notes) != 1 || notes[0].Path != "a/file" {
		t.Errorf("kept %v, notes %v", kept, notes)
	}
	if kept, notes := nameable(slices.Clone(all), nil, link.PatchForm); len(kept) != 3 || len(notes) != 0 {
		t.Errorf("in a patch: kept %v, notes %v", kept, notes)
	}
}

// A repository with SHA-256 takes a binary patch only with its own kind of names.
func TestAPatchForSHA256(t *testing.T) {
	dir := realDir(t)
	work, before := filepath.Join(dir, "work"), filepath.Join(dir, "before")
	write(t, before+"/a", "\x00one", 0o644)
	write(t, before+"/gone", "\x00", 0o644)
	for _, args := range [][]string{{"init", "--quiet", "--object-format=sha256"}, {"add", "--all"}, {"commit", "--quiet", "--message=x"}} {
		if out, err := gitHere(t, before, args...); err != nil {
			t.Fatal(out)
		}
	}
	copyTree(t, before, work)
	b := newBase(t, work)
	b.SHA256 = true
	write(t, work+"/a", "\x00two", 0o644)
	write(t, work+"/new", "\x00new", 0o644)
	if err := os.Remove(work + "/gone"); err != nil {
		t.Fatal(err)
	}
	answer, err := result(t, b, link.Result{Form: link.PatchForm})
	if err != nil {
		t.Fatal(err)
	}
	got, _, err := unpack(answer)
	if err != nil {
		t.Fatal(err)
	}
	write(t, dir+"/p", strings.TrimPrefix(got[link.PatchName], "file false "), 0o644)
	if out, err := gitHere(t, before, "apply", "--index", dir+"/p"); err != nil {
		t.Errorf("git does not take it: %s", out)
	}
}

func TestAResultThatNobodyWaitsFor(t *testing.T) {
	work := filepath.Join(realDir(t), "work")
	write(t, work+"/a", "one\n", 0o644)
	b := newBase(t, work)
	write(t, work+"/a", "two\n", 0o644)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	for _, form := range []string{link.PatchForm, link.ChangesForm} {
		if err := b.Result(ctx, link.Result{Form: form}, scan(t, work), io.Discard); !errors.Is(err, context.Canceled) {
			t.Errorf("%s: %v", form, err)
		}
	}
}

// The process of a put was killed. What it left goes with the next put, and is in no list before.
func TestWhatAKilledPutLeft(t *testing.T) {
	work := filepath.Join(realDir(t), "work")
	left := waiting + strings.Repeat("A", 26)
	write(t, work+"/"+left+"/0", "half", 0o600)
	write(t, work+"/"+waiting+"mine", "x", 0o644) // not one of these
	got, notes, err := unpack(ask(t, link.Get{Path: work}, nil))
	if err != nil || len(got) != 1 || !slices.Equal(notes, []string{left}) {
		t.Errorf("got %v, notes %v, %v", got, notes, err)
	}
	if code := failure(t, ask(t, link.Put{Path: work}, pack(t, file("a", "x")))); code != "" {
		t.Fatal(code)
	}
	if got := names(t, work); !slices.Equal(got, []string{waiting + "mine", "a"}) {
		t.Errorf("there is %v", got)
	}
}

// onFirst does something once, after the first bytes of an answer: the list of the files is made by then.
type onFirst struct {
	bytes.Buffer
	do func()
}

func (o *onFirst) Write(p []byte) (int, error) {
	if o.do != nil {
		o.do()
		o.do = nil
	}
	return o.Buffer.Write(p)
}

// A program writes a log on and on. While it lives, the log comes as long as it was in the list.
func TestAFileThatGrowsWhileItIsRead(t *testing.T) {
	for live, want := range map[bool]string{true: "", false: link.FailedChanged} {
		for name, change := range map[string]func(string) error{
			"grows": func(p string) error { return os.WriteFile(p, []byte("one and two"), 0o600) },
			"goes":  os.Remove,
		} {
			folder := realDir(t)
			log := filepath.Join(folder, "log")
			if err := os.WriteFile(log, []byte("one"), 0o600); err != nil {
				t.Fatal(err)
			}
			out := onFirst{do: func() {
				if err := change(log); err != nil {
					t.Error(err)
				}
			}}
			err := get(link.Get{Path: folder}, &out, live)
			if err != nil {
				_ = link.WriteMessage(&out, Failure(err))
			}
			want := want
			if name == "goes" {
				want = link.FailedChanged
			}
			if got := failure(t, out.Bytes()); got != want {
				t.Errorf("live %v, %s: %q", live, name, got)
			}
			if want == "" && !bytes.Contains(out.Bytes(), []byte("one")) || bytes.Contains(out.Bytes(), []byte("two")) {
				t.Errorf("live %v, %s: %q", live, name, out.String())
			}
		}
	}
}

// BenchmarkCheckpoint is what one look at the changes of a big folder costs: 20 000 files with 512 MiB, 10 of them changed.
func BenchmarkCheckpoint(b *testing.B) {
	folder, state := realDir(b), b.TempDir()
	content := bytes.Repeat([]byte("some text of a file\n"), 512<<20/20_000/20)
	for i := range 20_000 {
		path := filepath.Join(folder, strconv.Itoa(i/100), strconv.Itoa(i))
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			b.Fatal(err)
		}
		if err := os.WriteFile(path, content, 0o600); err != nil {
			b.Fatal(err)
		}
	}
	files := func() io.Reader {
		r, w := io.Pipe()
		go func() { _ = w.CloseWithError(get(link.Get{Path: folder, WithoutGit: true}, w, true)) }()
		return r
	}
	base, err := NewBase(folder, state, files())
	if err != nil {
		b.Fatal(err)
	}
	for i := range 10 {
		if err := os.WriteFile(filepath.Join(folder, "0", strconv.Itoa(i)), []byte("changed"), 0o600); err != nil {
			b.Fatal(err)
		}
	}
	b.ResetTimer()
	for b.Loop() {
		if err := base.Result(b.Context(), link.Result{Form: link.ChangesForm}, files(), io.Discard); err != nil {
			b.Fatal(err)
		}
	}
}
