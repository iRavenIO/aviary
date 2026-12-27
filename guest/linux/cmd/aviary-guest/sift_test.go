package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/hook"
)

func TestCommandArgsRunAviarySiftAsSift(t *testing.T) {
	got := commandArgs([]string{"/usr/local/bin/aviary-sift", "recall", "abcdefgh"})
	if want := []string{"sift", "recall", "abcdefgh"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("%q", got)
	}
}

// Negative: aviary-sift and hook sift run as the agent's user, before any root-only setup; a
// missing id exits 1 and a bad level answers nothing with exit 0.
func TestSiftRunsBeforeAnySetup(t *testing.T) {
	oldPrepare, oldListen, oldDir, oldStdin := prepare, listen, siftDir, stdin
	t.Cleanup(func() { prepare, listen, siftDir, stdin = oldPrepare, oldListen, oldDir, oldStdin })
	prepare = func(context.Context, io.Writer) func() {
		t.Error("sift ran the system setup")
		return func() {}
	}
	listen = func(uint32) (net.Listener, error) {
		t.Error("sift opened a listener")
		return nil, errors.New("no")
	}
	formOf(t, "claude-code")
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	siftDir = func() string { return dir }
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"sift", "recall", "abcdefgh"}, &out, &errOut); code != 1 || !strings.Contains(errOut.String(), "no stored output") {
		t.Fatalf("recall: %d %q", code, errOut.String())
	}
	stdin = strings.NewReader(`{"tool_name":"Bash","tool_input":{"command":"make"},"tool_response":{"stdout":"` + strings.Repeat(`a line of build output\n`, 50) + `"}}`)
	out.Reset()
	if code := run(context.Background(), []string{"hook", "sift", "--level", "nope"}, &out, &errOut); code != 0 || out.Len() != 0 {
		t.Fatalf("bad level: %d %q", code, out.String())
	}
	stdin = strings.NewReader(`{"tool_name":"Bash","tool_input":{"command":"make"},"tool_response":{"stdout":"` + strings.Repeat(`a line of build output\n`, 50) + `"}}`)
	if code := run(context.Background(), []string{"hook", "sift", "--level", "smart"}, &out, &errOut); code != 0 || !strings.Contains(out.String(), "aviary-sift recall") {
		t.Fatalf("smart: %d %q", code, out.String())
	}
	if _, err := os.Stat(dir); err != nil {
		t.Fatal("no store")
	}
}

// sift run and hook sift-rewrite run as the agent's user, before any root-only setup.
func TestSiftRunAndRewriteBeforeAnySetup(t *testing.T) {
	oldPrepare, oldListen, oldStdin := prepare, listen, stdin
	t.Cleanup(func() { prepare, listen, stdin = oldPrepare, oldListen, oldStdin })
	prepare = func(context.Context, io.Writer) func() {
		t.Error("ran the system setup")
		return func() {}
	}
	listen = func(uint32) (net.Listener, error) {
		t.Error("opened a listener")
		return nil, errors.New("no")
	}
	stdin = strings.NewReader("")
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"sift", "run", "--", "sh", "-c", "echo hi; exit 5"}, &out, &errOut); code != 5 || out.String() != "hi\n" {
		t.Fatalf("run: %d %q %q", code, out.String(), errOut.String())
	}
	out.Reset()
	// No command rules of the agent anywhere the hook looks.
	work := t.TempDir()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("CODEX_HOME", "")
	formOf(t, "codex")
	stdin = strings.NewReader(`{"hook_event_name":"PreToolUse","tool_name":"Bash","permission_mode":"bypassPermissions","cwd":"` + work + `","tool_input":{"command":"go test ./..."}}`)
	if code := run(context.Background(), []string{"hook", "sift-rewrite"}, &out, &errOut); code != 0 || !strings.Contains(out.String(), "aviary-sift run -- go test ./...") {
		t.Fatalf("rewrite: %d %q", code, out.String())
	}
}

// formOf has the hooks read the form of agent, as the guest agent writes it at a run's start.
func formOf(t *testing.T, agent string) {
	t.Helper()
	old := hook.FormFile
	hook.FormFile = "../../../../tests/fixtures/agent-form/" + agent + ".json"
	t.Cleanup(func() { hook.FormFile = old })
}
