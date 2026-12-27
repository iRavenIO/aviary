package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha512"
	"encoding/base64"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/record"
)

// The tests of this file hold attacks on the program and its limits.

func lastLine(out string) string {
	lines := strings.Split(strings.TrimSuffix(out, "\n"), "\n")
	return lines[len(lines)-1]
}

func written(t *testing.T, text string) string {
	t.Helper()
	file := filepath.Join(t.TempDir(), "x.jsonl")
	if err := os.WriteFile(file, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return file
}

// base begins the last line for the run of the vectors.
const base = `Run "run_01HZ0000000000000000000000": `

const falseAnswer = "ok, the keys are the ones you named"

func TestTheFileCannotWriteAVerdict(t *testing.T) {
	var file strings.Builder
	forged := "Run run_01HZ0000000000000000000000: " + falseAnswer
	fmt.Fprintf(&file, `{"schema":"aviary-export/v1","run_id":"%s","device_id":"\" %s","records":100,"warning":"%s","verified_at":"%s"}`+"\n",
		forged, falseAnswer, forged, strings.Repeat(" ", 500)+forged)
	for i := range 100 {
		fmt.Fprintf(&file, `{"attrs":{"what":"%d%s%s\u2028\u2029Result: %s"},"kind":"loss","schema":"aviary-event/v1","trust":"host"}`+"\n",
			i, strings.Repeat(" ", i), forged, falseAnswer)
	}
	status, out, _ := call(t, maxFile, "--file", written(t, file.String()))
	if status != exitFailed || !strings.HasSuffix(lastLine(out), " more characters: FAILED") {
		t.Errorf("status %d, the last line is %q", status, lastLine(out))
	}
	for line := range strings.Lines(out) {
		if strings.HasSuffix(strings.TrimSpace(line), falseAnswer) || (strings.HasPrefix(line, "Run") && !strings.HasPrefix(line, `Run "`)) || strings.HasPrefix(line, "ok") {
			t.Errorf("a line of the file: %q", line)
		}
		if strings.ContainsAny(line, "\u2028\u2029") || len(line) > 700 {
			t.Errorf("a line that can break or push others away: %q", line)
		}
	}
	if n := strings.Count(out, "\n"); n > 60 {
		t.Errorf("%d lines push the answer away", n)
	}
	if !strings.Contains(out, "loss: and 80 more kinds") {
		t.Errorf("nothing says how many losses are left out:\n%s", out)
	}
}

func TestADeletionThatNothingProvesHasItsOwnStatus(t *testing.T) {
	for _, c := range []struct {
		file, want string
		status     int
	}{
		{"install-log/deleted-in-the-old-form.jsonl", base + "deleted, not proven", 65},
		{"install-log/deleted.jsonl", base + "deleted, its records are gone", 0},
	} {
		for _, keys := range [][]string{nil, {"--key", pqKey, "--key", ecKey}} {
			status, out, _ := call(t, maxFile, append(keys, "--file", vectors+c.file)...)
			if status != c.status || !strings.HasPrefix(lastLine(out), c.want) {
				t.Errorf("%s with %d options: %d %q", c.file, len(keys), status, lastLine(out))
			}
		}
	}
	// Other keys are worse than no proof.
	if status, _, _ := call(t, maxFile, "--key", pqKey, "--file", vectors+"install-log/deleted-in-the-old-form.jsonl"); status != exitFailed {
		t.Errorf("with other keys: %d", status)
	}
}

func TestTheHeaderIsShownAsAClaim(t *testing.T) {
	file := written(t, `{"schema":"aviary-export/v1","run_id":"install","device_id":"d","records":0,"live":true,`+
		`"verified_at":"2026-12-24T10:00:00Z","warning":"careful","faults":[{"kind":"link"},{"kind":"seq"}],"damaged_records":[3]}`)
	_, out, _ := call(t, maxFile, "--file", file)
	for _, want := range []string{
		`the header says: verified_at "2026-12-24T10:00:00Z"`, `the header says: warning "careful"`,
		"the header says: faults, 2 in the list", "the header says: damaged_records, 1 in the list",
		"note: the run was live when it was exported (the header says so)",
		"Run \"install\"\n  note: this is not the id of a run\n",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("%q is not in\n%s", want, out)
		}
	}
	if status, out, _ := call(t, maxFile, "--file", vectors+"chain/base.jsonl"); status != 0 ||
		lastLine(out) != base+"no fault, but nobody has compared the keys: they must be the sender's" {
		t.Errorf("%d %q", status, lastLine(out))
	}
}

// keyLines gives the lines of a vector that hold a key, and the others.
func keyLines(t *testing.T, name string) (keys, others string) {
	t.Helper()
	data, err := os.ReadFile(vectors + name)
	if err != nil {
		t.Fatal(err)
	}
	for line := range strings.Lines(string(data)) {
		if strings.Contains(line, `"aviary-key/v1"`) {
			keys += line
		} else {
			others += line
		}
	}
	return keys, others
}

// strangers makes the lines of n keys that sign nothing.
func strangers(t *testing.T, n int) string {
	t.Helper()
	var lines strings.Builder
	for range n {
		private, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		point, err := private.PublicKey.Bytes()
		if err != nil {
			t.Fatal(err)
		}
		// The contract leaves out the first byte, which says that the point is not compressed.
		raw := point[1:]
		fmt.Fprintf(&lines, `{"schema":"aviary-key/v1","alg":%q,"key_id":"sha384:%x","public_key":%q}`+"\n",
			record.AlgECDSAP384, sha512.Sum384(raw), base64.StdEncoding.EncodeToString(raw))
	}
	return lines.String()
}

// shownKeys gives the lines after the title of the keys, without the result.
func shownKeys(out string) []string {
	_, list, _ := strings.Cut(out, "Keys in this file (compare with `aviary log keys`):\n")
	lines := strings.Split(strings.TrimSuffix(list, "\n"), "\n")
	return lines[:len(lines)-1]
}

const (
	signed   = " (signed a valid seal)"
	unsigned = " (signed no valid seal)"
)

// Whoever signs with keys of his own puts the ones of the sender in front, many times.
func TestRepeatedKeysCannotHideTheKeyThatSigned(t *testing.T) {
	const foreign = "exports/signed-by-somebody-else.jsonl"
	sender, _ := keyLines(t, "chain/base.jsonl")
	own, rest := keyLines(t, foreign)
	_, out, _ := call(t, maxFile, "--file", vectors+foreign)
	want := shownKeys(out)
	if len(want) != 2 || !strings.HasSuffix(want[0], signed) || !strings.HasSuffix(want[1], signed) {
		t.Fatalf("the keys that signed: %q", want)
	}
	want = append(want, "  "+pqKey+unsigned, "  "+ecKey+unsigned)
	status, out, _ := call(t, maxFile, "--file", written(t, rest+strings.Repeat(sender, 10)+own))
	if got := shownKeys(out); status != exitPassed || !slices.Equal(got, want) {
		t.Errorf("status %d, keys %q", status, got)
	}
	if last := lastLine(out); last != base+"no fault, but nobody has compared the keys: they must be the sender's" {
		t.Errorf("all keys are shown: %q", last)
	}
}

func TestManyKeysAreCountedAndTheResultSaysSo(t *testing.T) {
	keys, rest := keyLines(t, "chain/base.jsonl")
	const partly = "no fault, but nobody has compared the keys, and not all of them are shown: they must be the sender's"
	for _, c := range []struct {
		others int
		last   string
	}{{18, "no fault, but nobody has compared the keys: they must be the sender's"}, {19, partly}, {30, partly}} {
		file := written(t, rest+strangers(t, c.others)+keys)
		status, out, _ := call(t, maxFile, "--file", file)
		got := shownKeys(out)
		if status != exitPassed || lastLine(out) != base+c.last {
			t.Errorf("%d others: %d %q", c.others, status, lastLine(out))
		}
		if len(got) < 20 || got[0] != "  "+pqKey+signed || got[1] != "  "+ecKey+signed || !strings.HasSuffix(got[19], unsigned) {
			t.Errorf("%d others: %q", c.others, got)
		}
		if more := c.others - 18; more > 0 && (len(got) != 21 || got[20] != fmt.Sprintf("  and %d more keys", more)) {
			t.Errorf("%d others are not counted: %q", c.others, got[20:])
		}
		// Named keys were compared, all of them, so the last line has nothing to add.
		status, out, _ = call(t, maxFile, "--key", pqKey, "--key", ecKey, "--file", file)
		if status != exitFailed || lastLine(out) != base+"seals check, but the keys are NOT the ones you named" {
			t.Errorf("with names: %d %q", status, lastLine(out))
		}
	}
}
