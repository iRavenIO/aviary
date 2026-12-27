package recordsqlite

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/record"
)

const (
	// keptLog is an export that this module wrote. It stands still, so that a change of the writer shows,
	// and so that a verifier in another language can read it with no Go.
	keptLog = "testdata/whole-run.jsonl"
	// writeKept writes the file again. The seals differ each time.
	writeKept = "AVIARY_WRITE_KEPT_LOG"
	// swiftProgram names the built program `aviary`. Without it the comparison is left out.
	swiftProgram = "AVIARY_VERIFY_PROGRAM"
)

// wholeRun writes the same run each time: fixed ids, times and keys. It has everything that the writer
// makes: markers, a clock that steps back, a loss, seals at the interval and at the end, a late record.
func wholeRun(t *testing.T) (*record.Writer, []byte) {
	t.Helper()
	ctx := t.Context()
	store, err := Open(filepath.Join(t.TempDir(), "log.db"))
	must(t, err)
	t.Cleanup(func() { _ = store.Close() })
	now, ids := int64(1766000000000000), 0
	w, err := newWriter(store, func(o *record.WriterOptions) {
		o.DeviceID = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10"
		o.Clock = func() int64 { return now }
		o.EventID = func(int64) string { ids++; return fmt.Sprintf("0192f0c4-7b3a-7c1e-8a52-%012x", ids) }
	})
	must(t, err)
	must(t, w.NotePolicy(ctx, nil))
	person := record.Actor{Kind: "person", ID: "alice@example.com", VouchedBy: "cluster"}
	must(t, w.NewRun(ctx, testRun))
	_, err = w.Start(ctx, testRun, record.Start{HeartbeatSeconds: 60, NoPolicy: true}, person)
	must(t, err)
	text := func(name, value string) record.Member { return record.Field(name, record.TextValue(value)) }
	opened := record.Event{Kind: "process", Origin: "host.vm", Trust: "host", Outcome: "ok", Summary: "Exec opened", Actor: &person,
		Attrs: record.ObjectValue(text("act", "exec"), text("step", "opened"), text("id", "main"),
			record.Field("argv", record.ArrayValue(record.TextValue("sh"), record.TextValue("-c"), record.TextValue("echo \"é\u2028<&>\""))))}
	_, err = w.Append(ctx, testRun, opened, netEvent(3))
	must(t, err)
	for _, step := range []int64{60, 60, -3000, 60, 60} {
		now += step * 1_000_000
		_, err = w.Heartbeat(ctx, testRun)
		must(t, err)
		_, err = w.Append(ctx, testRun, netEvent(4))
		must(t, err)
	}
	must(t, w.Lose(ctx, testRun, record.Loss{What: "row", Count: 2, FromTs: now + 5, Reason: "the spool was full"}))
	now += 30_000_000
	_, err = w.End(ctx, testRun, record.End{State: "interrupted", TimeLimit: true, Actor: &record.Actor{Kind: "system", VouchedBy: "cluster"}})
	must(t, err)
	now += 1_000_000
	_, err = w.Append(ctx, testRun, netEvent(5))
	must(t, err)
	var file bytes.Buffer
	_, err = w.Export(ctx, testRun, &file, false)
	must(t, err)
	return w, file.Bytes()
}

// withoutSignatures gives the lines of a file with only what each seal signs: a signature is another one
// each time.
func withoutSignatures(t *testing.T, file []byte) []string {
	t.Helper()
	var out []string
	for line := range strings.Lines(string(file)) {
		var seal struct{ Schema, Bytes string }
		if err := json.Unmarshal([]byte(line), &seal); err == nil && seal.Schema == "aviary-seal/v1" {
			signed, err := base64.StdEncoding.DecodeString(seal.Bytes)
			must(t, err)
			value, err := record.Parse(signed, record.MaxLine)
			must(t, err)
			body, err := record.ObjectValue(slices.DeleteFunc(value.Members(), func(m record.Member) bool { return m.Name == "signatures" })...).Canonical()
			must(t, err)
			line = string(body)
		}
		out = append(out, line)
	}
	return out
}

func TestTheKeptLog(t *testing.T) {
	_, file := wholeRun(t)
	if os.Getenv(writeKept) != "" {
		must(t, os.MkdirAll(filepath.Dir(keptLog), 0o755))
		must(t, os.WriteFile(keptLog, file, 0o600))
	}
	kept, err := os.ReadFile(keptLog)
	must(t, err)
	if got, want := withoutSignatures(t, file), withoutSignatures(t, kept); !slices.Equal(got, want) {
		for i := range min(len(got), len(want)) {
			if got[i] != want[i] {
				t.Fatalf("line %d: got  %.900s\nwant %.900s", i+1, got[i], want[i])
			}
		}
		t.Fatalf("%d lines, not %d", len(got), len(want))
	}
	export, err := record.ReadExport(kept)
	must(t, err)
	if got := export.Verify(record.PolicyHybrid); !got.Passed() || got.Records != 16 || *got.SealedThrough != 16 || got.Losses["row"] != 1 {
		t.Errorf("got %+v", got)
	}
}

// The Swift program on files that were written here. It has an empty home folder, and the system keeps it
// from the network, from writing, from the daemon and from the data folders of an installed Aviary.
func TestSwiftTakesALogOfThisWriter(t *testing.T) {
	program := os.Getenv(swiftProgram)
	if program == "" || runtime.GOOS != "darwin" {
		t.Skipf("set %s to the program aviary to compare with it", swiftProgram)
	}
	home, err := os.UserHomeDir()
	must(t, err)
	folder := t.TempDir()
	rules := filepath.Join(folder, "rules.sb")
	must(t, os.WriteFile(rules, fmt.Appendf(nil, `(version 1)
(allow default)
(deny network*)
(deny mach-lookup (global-name-regex #"^com\.iraven\."))
(deny process-exec* (literal "/usr/bin/open"))
(deny file-write*)
(allow file-write* (literal "/dev/null") (literal "/dev/dtracehelper") (literal "/dev/tty"))
(deny file-read* (subpath %q) (subpath %q))
`, home+"/.aviary", home+"/Library/Application Support/Aviary"), 0o600))
	signers, err := testKeys()
	must(t, err)
	verify := func(name string, file []byte) (int, string) {
		path := filepath.Join(folder, name)
		must(t, os.WriteFile(path, file, 0o600))
		run := exec.Command("/usr/bin/sandbox-exec", "-f", rules, program, "verify", "--file", path,
			"--key", signers[0].Public().ID(), "--key", signers[1].Public().ID())
		run.Env = []string{"HOME=" + folder, "NO_COLOR=1", "AVIARY_ROOT=" + folder + "/none"}
		out, _ := run.CombinedOutput()
		t.Logf("%s: status %d\n%s", name, run.ProcessState.ExitCode(), out)
		return run.ProcessState.ExitCode(), string(out)
	}
	w, fresh := wholeRun(t)
	kept, err := os.ReadFile(keptLog)
	must(t, err)
	for name, file := range map[string][]byte{"fresh": fresh, "kept": kept} {
		if status, _ := verify(name, file); status != 0 {
			t.Errorf("%s: status %d", name, status)
		}
	}
	if status, _ := verify("changed", bytes.Replace(fresh, []byte("GET 3"), []byte("GET 8"), 1)); status != 70 {
		t.Errorf("a changed file: status %d", status)
	}
	must(t, w.Delete(t.Context(), testRun, "admin"))
	var deleted bytes.Buffer
	_, err = w.Export(t.Context(), testRun, &deleted, false)
	must(t, err)
	if status, out := verify("deleted", deleted.Bytes()); status != 0 || !strings.Contains(out, "deleted") {
		t.Errorf("a deleted run: status %d", status)
	}
}
