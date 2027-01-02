package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const (
	vectors = "../../../../tests/fixtures/record-vectors/"
	pqKey   = "sha384:a22c8be72a69ea365693a188e587f68a678ffb8846d14eb6bd2013154a5e3dfb3ad434346b8aa3752ed4576428bc4e76"
	ecKey   = "sha384:aae0c75b6d95a34bc66d6c217de9e5c802cd5cd40b74f77f16c83d1c2cbd93b468eb9581ff131201d3168a8680d804c8"
)

func call(t *testing.T, limit int64, args ...string) (status int, out, complaint string) {
	t.Helper()
	var stdout, stderr strings.Builder
	status = run(args, &stdout, &stderr, limit)
	return status, stdout.String(), stderr.String()
}

func TestAnswers(t *testing.T) {
	for _, c := range []struct {
		file, args, want string
		status           int
	}{
		{"chain/base.jsonl", "", "Run \"run_01HZ0000000000000000000000\"\n  8 records, sealed through record 8\n", 0},
		{"chain/base.jsonl", "", "Keys in this file (compare with `aviary log keys`):\n  " + pqKey + " (signed a valid seal)\n  " + ecKey + " (signed a valid seal)\nRun \"run_01HZ0000000000000000000000\": no fault, but nobody has", 0},
		{"chain/base.jsonl", "--key " + pqKey + " --key " + ecKey, "\nRun \"run_01HZ0000000000000000000000\": ok, the keys are the ones you named\n", 0},
		{"chain/base.jsonl", "--key " + pqKey, "\nRun \"run_01HZ0000000000000000000000\": seals check, but the keys are NOT the ones you named\n", 70},
		{"chain/last-summary-changed.jsonl", "", "  8 records, sealed through record 3\n  fault: seal at record 8: ", 70},
		{"install-log/deleted.jsonl", "--key " + pqKey + " --key " + ecKey, "\nRun \"run_01HZ0000000000000000000000\": deleted, its records are gone (ok, the keys are the ones you named)\n", 0},
		{"install-log/deleted-in-the-old-form.jsonl", "--key " + pqKey + " --key " + ecKey, "\nRun \"run_01HZ0000000000000000000000\": deleted, not proven (the keys are the ones you named)\n", 65},
		{"exports/no-keys.jsonl", "", "  none\nRun \"run_01HZ0000000000000000000000\": FAILED\n", 70},
		{"seals/only-ml-dsa.jsonl", "", "\nRun \"run_01HZ0000000000000000000000\": FAILED\n", 70},
		{"seals/only-ml-dsa.jsonl", "--policy pq", "\nRun \"run_01HZ0000000000000000000000\": no fault, but", 0},
	} {
		status, out, complaint := call(t, maxFile, append(strings.Fields(c.args), "--file", vectors+c.file)...)
		if status != c.status || !strings.Contains(out, c.want) || complaint != "" {
			t.Errorf("%s %s: %d\n%s%s", c.file, c.args, status, out, complaint)
		}
	}
}

func TestWhatIsNotChecked(t *testing.T) {
	base := vectors + "chain/base.jsonl"
	for name, c := range map[string]struct {
		status int
		args   []string
	}{
		"nothing":            {exitUsage, nil},
		"no file":            {exitUsage, []string{"--policy", "pq"}},
		"a policy":           {exitUsage, []string{"--policy", "none", "--file", base}},
		"an option":          {exitUsage, []string{"--trust", "--file", base}},
		"a second file":      {exitUsage, []string{"--file", base, base}},
		"a file that is not": {exitFailed, []string{"--file", vectors + "nothing"}},
		"a folder":           {exitFailed, []string{"--file", vectors}},
		"a device":           {exitFailed, []string{"--file", "/dev/zero"}},
		"no export":          {exitFailed, []string{"--file", vectors + "exports/no-header.jsonl"}},
	} {
		if status, out, complaint := call(t, maxFile, c.args...); status != c.status || out != "" || complaint == "" {
			t.Errorf("%s: %d %q %q", name, status, out, complaint)
		}
	}
	info, err := os.Stat(base)
	if err != nil {
		t.Fatal(err)
	}
	if status, _, complaint := call(t, info.Size()-1, "--file", base); status != exitFailed || !strings.Contains(complaint, "more than") {
		t.Errorf("a file over the limit: %d %q", status, complaint)
	}
	if status, _, _ := call(t, info.Size(), "--file", base); status != exitPassed {
		t.Errorf("a file of exactly the limit: %d", status)
	}
	if status, out, _ := call(t, maxFile, "--help"); status != exitPassed || !strings.Contains(out, "--file") {
		t.Errorf("--help: %d", status)
	}
}

func TestAFileThatBeginsLaterIsNoWholeRun(t *testing.T) {
	status, out, _ := call(t, maxFile, "--file", vectors+"../record-vectors-go/begins-later.jsonl")
	lines := strings.Split(strings.TrimSpace(out), "\n")
	if status != exitUnproven || !strings.Contains(out, "not the whole run. It was checked from record 3 on") ||
		!strings.Contains(lines[len(lines)-1], ": only from record 3 on (") {
		t.Errorf("%d %s", status, out)
	}
	status, out, _ = call(t, maxFile, "--file", vectors+"../record-vectors-go/begins-later-unsaid.jsonl")
	if status != exitFailed || strings.Contains(out, "whole run") {
		t.Errorf("%d %s", status, out)
	}
}

func TestTheLogOfAService(t *testing.T) {
	status, out, _ := call(t, maxFile, "--file", vectors+"../record-vectors-go/relayed.jsonl")
	lines := strings.Split(strings.TrimSpace(out), "\n")
	if status != exitPassed || !strings.HasPrefix(lines[0], "Stream of a service \"") ||
		!strings.HasPrefix(lines[len(lines)-1], "Stream of a service \"") || !strings.Contains(out, "2 of them are relayed") {
		t.Errorf("%d %s", status, out)
	}
}

func TestNothingInTheFileReachesTheTerminal(t *testing.T) {
	evil := `\u001b]0;x\u0007\u001b[2J\r\n\u202E\u009b31m`
	folder := t.TempDir()
	for name, text := range map[string]string{
		"run":     `{"schema":"aviary-export/v1","run_id":"` + evil + `","device_id":"d","records":0}`,
		"schema":  `{"schema":"aviary-export/v1","run_id":"r","device_id":"d","records":0}` + "\n" + `{"schema":"` + evil + `"}`,
		"loss":    `{"schema":"aviary-export/v1","run_id":"r","device_id":"d","records":1}` + "\n" + `{"attrs":{"what":"` + evil + `"},"kind":"loss","schema":"aviary-event/v1","trust":"host"}`,
		"\x1b[2J": "no export",
	} {
		file := filepath.Join(folder, name)
		if err := os.WriteFile(file, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		_, out, complaint := call(t, maxFile, "--file", file)
		_, _, usage := call(t, maxFile, "--"+name)
		for _, char := range out + complaint + usage {
			if char != '\n' && (char < 0x20 || (char >= 0x7F && char < 0xA0) || char == 0x202E) {
				t.Errorf("%q: %U in %q", name, char, out+complaint+usage)
				break
			}
		}
		if name != "\x1b[2J" && !strings.Contains(out+complaint, `\u{1B}`) {
			t.Errorf("%s: what the file says is not shown: %q", name, out+complaint)
		}
	}
}

type full struct{}

func (full) Write([]byte) (int, error) { return 0, errors.New("full") }

// Who reads only the exit code must not take a lost answer for a good one.
func TestALostAnswerIsNoGoodOne(t *testing.T) {
	if status := run([]string{"--file", vectors + "chain/base.jsonl"}, full{}, full{}, maxFile); status != exitFailed {
		t.Errorf("got %d", status)
	}
}
