package record

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"maps"
	"math/rand/v2"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
)

// honestFiles are the export files of the vectors that pass and are signed with the first keys.
func honestFiles(t testing.TB) map[string][]byte {
	t.Helper()
	keys := newWorld(t).ids()
	out := map[string][]byte{}
	for group := range vectorGroups {
		for _, c := range readCases(t, group) {
			if c.NotAnExport || len(c.Faults) > 0 || filepath.Ext(c.File) != ".jsonl" || c.Policy != "hybrid" {
				continue
			}
			data := readFile(t, c.File)
			export, err := ReadExport(data)
			if err != nil {
				t.Fatal(err)
			}
			if export.Verify(PolicyHybrid).Passed() && export.KeysAre(keys...) {
				out[c.File] = data
			}
		}
	}
	if len(out) < 30 {
		t.Fatalf("only %d files of the vectors pass", len(out))
	}
	return out
}

// changed gives another file. others is a pool of lines of all files.
func changed(r *rand.Rand, data []byte, others [][]byte) (string, []byte) {
	lines := bytes.Split(bytes.TrimSuffix(data, []byte{lineFeed}), []byte{lineFeed})
	at := r.IntN(len(lines))
	for len(lines[at]) == 0 {
		at = r.IntN(len(lines))
	}
	line := slices.Clone(lines[at])
	name := ""
	switch kind := r.IntN(12); kind {
	case 0:
		name = "a bit"
		line[r.IntN(len(line))] ^= 1 << r.IntN(8)
	case 1:
		name = "a byte out"
		i := r.IntN(len(line))
		line = slices.Delete(line, i, i+1)
	case 2:
		name = "a byte in"
		line = slices.Insert(line, r.IntN(len(line)+1), []byte{0, ' ', '"', '0', '\r', '\n', 0x1b, 0x80, '}'}[r.IntN(9)])
	case 3:
		name = "a line out"
		lines = slices.Delete(lines, at, at+1)
	case 4:
		name = "a line twice"
		lines = slices.Insert(lines, r.IntN(len(lines)+1), line)
	case 5:
		name = "two lines exchanged"
		other := r.IntN(len(lines))
		lines[at], lines[other] = lines[other], lines[at]
	case 6:
		name = "a line of another file in"
		lines = slices.Insert(lines, 1+r.IntN(len(lines)), others[r.IntN(len(others))])
	case 7:
		name = "a line for one of another file"
		lines[at] = others[r.IntN(len(others))]
	case 8:
		name = "cut off"
		lines = lines[:at+1]
		lines[at] = line[:r.IntN(len(line)+1)]
	case 9:
		// The count and the lines change together, as a careful forger does it.
		name = "a record out, and the count"
		_, count := countOf(lines[0])
		if count == 0 {
			lines = lines[:1]
			break
		}
		i := 1 + r.IntN(count)
		lines = slices.Delete(lines, i, i+1)
		lines[0] = withCount(lines[0], count-1)
	case 10:
		name = "a digit"
		var digits []int
		for i, c := range line {
			if digit(c) {
				digits = append(digits, i)
			}
		}
		if len(digits) > 0 {
			line[digits[r.IntN(len(digits))]] = byte('0' + r.IntN(10))
		}
	case 11:
		name = "a bit inside base64"
		line = insideBase64(r, line)
	}
	if !strings.Contains(name, "line") && !strings.Contains(name, "cut") && !strings.Contains(name, "count") {
		lines[at] = line
	}
	return name, append(bytes.Join(lines, []byte{lineFeed}), lineFeed)
}

var (
	countForm  = regexp.MustCompile(`"records":(\d+)`)
	base64Form = regexp.MustCompile(`"(?:body|bytes|public_key)":"([^"]+)"`)
)

func countOf(header []byte) (ok bool, count int) {
	m := countForm.FindSubmatch(header)
	if m == nil {
		return false, 0
	}
	count, _ = strconv.Atoi(string(m[1]))
	return true, count
}

func withCount(header []byte, count int) []byte {
	return countForm.ReplaceAll(header, fmt.Appendf(nil, `"records":%d`, count))
}

func insideBase64(r *rand.Rand, line []byte) []byte {
	m := base64Form.FindSubmatchIndex(line)
	if m == nil {
		return line
	}
	raw, err := base64.StdEncoding.DecodeString(string(line[m[2]:m[3]]))
	if err != nil {
		return line
	}
	raw[r.IntN(len(raw))] ^= 1 << r.IntN(8)
	return slices.Concat(line[:m[2]], []byte(base64.StdEncoding.EncodeToString(raw)), line[m[3]:])
}

type changedFile struct {
	from, how string
	data      []byte
}

func changedFiles(t testing.TB, count int) []changedFile {
	t.Helper()
	files := honestFiles(t)
	names := slices.Sorted(maps.Keys(files))
	var pool [][]byte
	for _, name := range names {
		for line := range bytes.SplitSeq(files[name], []byte{lineFeed}) {
			if len(line) > 0 {
				pool = append(pool, line)
			}
		}
	}
	r := rand.New(rand.NewPCG(12, 4))
	out := make([]changedFile, count)
	for i := range out {
		name := names[i%len(names)]
		how, data := changed(r, files[name], pool)
		out[i] = changedFile{name, how, data}
	}
	return out
}

// No change of an export file may leave it trusted, unless every record, the run and the sender are
// the same to the byte. What section 13 of the contract lets pass (a line of the installation log less,
// an earlier seal less, another order of the lines after the records) changes none of these.
func TestAChangedFileIsNeverTrusted(t *testing.T) {
	files := honestFiles(t)
	keys := newWorld(t).ids()
	records := func(x *Export) [][]byte { return slices.Collect(x.Lines()) }
	// A deleted run has no records. What it says is in the entry that tells of the deletion.
	stones := func(x *Export) string {
		var out []string
		for _, entry := range x.install {
			if entry.Kind == entryTombstone && entry.RunID != nil && *entry.RunID == x.RunID {
				out = append(out, string(entry.Body))
			}
		}
		return strings.Join(slices.Compact(out), "\n")
	}
	counts := map[string]int{}
	for i, file := range changedFiles(t, 3000) {
		if bytes.Equal(file.data, files[file.from]) {
			counts["the same"]++
			continue
		}
		was, err := ReadExport(files[file.from])
		if err != nil {
			t.Fatal(err)
		}
		export, err := ReadExport(file.data)
		if err != nil {
			counts["no export"]++
			continue
		}
		if _, ok := export.Trusted(PolicyHybrid, was.RunID, keys...); !ok {
			counts["refused"]++
			continue
		}
		counts["trusted"]++
		if was.DeviceID != export.DeviceID || !slices.EqualFunc(records(was), records(export), bytes.Equal) ||
			stones(was) != stones(export) {
			t.Errorf("change %d of %s (%s): trusted, and it says something else", i, file.from, file.how)
		}
	}
	t.Logf("%v", counts)
	// Without enough of each the test would show little.
	if counts["refused"] < 1000 || counts["no export"] < 200 || counts["trusted"] < 50 {
		t.Errorf("the changes do not reach far enough: %v", counts)
	}
}

// swiftProgram names the built program `aviary`. Without it the test below is left out: this module
// needs no Swift.
const swiftProgram = "AVIARY_VERIFY_PROGRAM"

// The same files for the Swift verifier, with the keys named and without. It runs with an empty home folder,
// and the system keeps it from the network, from writing, and from the data folders of an installed Aviary.
//
// Without named keys it asks the daemon of this Mac for its keys. It must find none, so it looks for a
// development daemon that does not exist (AVIARY_ROOT, which a Debug build reads), and the system lets it
// reach no daemon and start no app. It gives up after ten seconds, so fewer files go that way, many at once.
func TestSwiftGivesTheSameAnswers(t *testing.T) {
	program := os.Getenv(swiftProgram)
	if program == "" || runtime.GOOS != "darwin" {
		t.Skipf("set %s to the program aviary to compare with it", swiftProgram)
	}
	home, err := os.UserHomeDir()
	if err != nil {
		t.Fatal(err)
	}
	folder := t.TempDir()
	rules := filepath.Join(folder, "rules.sb")
	if err := os.WriteFile(rules, fmt.Appendf(nil, `(version 1)
(allow default)
(deny network*)
(deny mach-lookup (global-name-regex #"^com\.iraven\."))
(deny process-exec* (literal "/usr/bin/open"))
(deny file-write*)
(allow file-write* (literal "/dev/null") (literal "/dev/dtracehelper") (literal "/dev/tty"))
(deny file-read* (subpath %q) (subpath %q))
`, home+"/.aviary", home+"/Library/Application Support/Aviary"), 0o600); err != nil {
		t.Fatal(err)
	}
	own := filepath.Join(folder, "aviary-verify")
	if out, err := exec.Command("go", "build", "-o", own, "./cmd/aviary-verify").CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	keys := newWorld(t).ids()
	files := changedFiles(t, 4000)
	for group := range vectorGroups {
		for _, c := range readCases(t, group) {
			if filepath.Ext(c.File) == ".jsonl" {
				files = append(files, changedFile{c.File, "nothing", readFile(t, c.File)})
			}
		}
	}
	files = append(files, hostileFiles(t)...)
	type task struct {
		file  int
		named bool
	}
	work := make(chan task)
	var mu sync.Mutex
	answers := map[string]int{}
	var group sync.WaitGroup
	for worker := range runtime.NumCPU() + 96 {
		group.Go(func() {
			path := filepath.Join(folder, fmt.Sprintf("%d.jsonl", worker))
			for task := range work {
				i, options := task.file, []string{"--file", path}
				if task.named {
					options = append(options, "--key", keys[0], "--key", keys[1])
				}
				if err := os.WriteFile(path, files[i].data, 0o600); err != nil {
					t.Error(err)
					continue
				}
				said := func(program ...string) string {
					args := append([]string{"-f", rules}, program...)
					run := exec.Command("/usr/bin/sandbox-exec", append(args, options...)...)
					run.Env = []string{"HOME=" + folder, "NO_COLOR=1", "AVIARY_ROOT=" + folder + "/none"}
					// The status is part of the answer, so an error of its own says nothing more.
					var errors bytes.Buffer
					run.Stderr = &errors
					out, _ := run.Output()
					// The two programs name themselves and the file in their own way before the reason.
					_, why, _ := strings.Cut(errors.String(), " is not an export file: ")
					return fmt.Sprintf("status %d\n%s%s", run.ProcessState.ExitCode(), out, why)
				}
				ours, theirs := said(own), said(program, "verify")
				if ours != theirs {
					t.Errorf("%d of %s (%s), keys named %t:\nGo:\n%s\nSwift:\n%s", i, files[i].from, files[i].how, task.named, ours, theirs)
				}
				mu.Lock()
				lines := strings.Split(strings.TrimSpace(ours), "\n")
				_, result, _ := strings.Cut(lines[len(lines)-1], `": `)
				answers[lines[0]+" "+result]++
				mu.Unlock()
			}
		})
	}
	for i := range files {
		work <- task{i, true}
		// All the files that were made on purpose, and some of the changed ones.
		if i < 500 || i >= 4000 {
			work <- task{i, false}
		}
	}
	close(work)
	group.Wait()
	t.Logf("%d files: %v", len(files), answers)
}
