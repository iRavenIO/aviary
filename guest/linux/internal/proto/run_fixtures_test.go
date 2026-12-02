package proto

import (
	"bytes"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"testing"
)

// The values of the run-VM fixtures: the Swift test's GuestFixtures.runExpected.

var fixtureRunID = "run_" + fixtureULID

func baseConfigureRun() ConfigureRun {
	return ConfigureRun{
		RunID: fixtureRunID, FilesystemMode: "isolated", ShareTag: "share",
		MountPath: "/Users/dev/projects/demo", WorkspaceSubpath: "workspace",
		GuestUser:      GuestUser{Name: "agent", UID: 1000, GID: 1000, Home: "/home/agent"},
		WorkingFolder:  "/Users/dev/projects/demo/packages/app",
		Environment:    map[string]string{"LANG": "en_US.UTF-8", "TERM": "xterm-256color"},
		Argv:           []string{"claude", "--version"},
		VMLocalFolders: []string{"node_modules", "packages/app/node_modules"},
		HomeFiles: []HomeFile{
			{Path: ".claude.json", Mode: "0600", Data: []byte("{\"theme\":\"dark\"}\n")},
			{Path: ".config/aviary/empty", Mode: "0644", Data: []byte{}},
		},
		Persist: []string{},
	}
}

// persistRun is configure-run-minimal with these persist entries.
func persistRun(persist ...string) ConfigureRun {
	return runWith(func(r *ConfigureRun) {
		r.WorkingFolder = r.MountPath
		r.Environment = map[string]string{}
		r.Argv = []string{"/bin/bash"}
		r.VMLocalFolders = []string{}
		r.HomeFiles = []HomeFile{}
		r.Persist = persist
	})
}

func runWith(change func(*ConfigureRun)) ConfigureRun {
	run := baseConfigureRun()
	change(&run)
	return run
}

func startWith(change func(*StartAgent)) StartAgent {
	s := StartAgent{Columns: 80, Rows: 24, Term: "xterm-256color", Stdin: "tty", Stdout: "tty", Stderr: "tty"}
	change(&s)
	return s
}

func runExpectedValues() map[string]Message {
	long := "/" + strings.Repeat("a", 4095)
	env64 := map[string]string{}
	for i := range 64 {
		env64[fmt.Sprintf("V%d", i)] = "1"
	}
	folders64 := make([]string, 64)
	for i := range folders64 {
		folders64[i] = fmt.Sprintf("d%d", i)
	}
	files16 := make([]HomeFile, 16)
	for i := range files16 {
		files16[i] = HomeFile{Path: fmt.Sprintf("f%d", i), Mode: "0600", Data: []byte{}}
	}
	argv64 := make([]string, 64)
	for i := range argv64 {
		argv64[i] = "a"
	}
	return map[string]Message{
		"agent-exited":        AgentExited{Code: 0, Signal: 0},
		"agent-exited-signal": AgentExited{Code: 0, Signal: 9},
		"agent-exited-max":    AgentExited{Code: 255, Signal: 64},
		"configure-run":       baseConfigureRun(),
		"configure-run-minimal": runWith(func(r *ConfigureRun) {
			r.WorkingFolder = r.MountPath
			r.Environment = map[string]string{}
			r.Argv = []string{"/bin/bash"}
			r.VMLocalFolders = []string{}
			r.HomeFiles = []HomeFile{}
		}),
		"configure-run-empty-later-argument": runWith(func(r *ConfigureRun) { r.Argv = []string{"sh", "-c", ""} }),
		"configure-run-with-ca": runWith(func(r *ConfigureRun) {
			r.CACertificate = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n"
		}),
		"configure-run-mount-path-max": runWith(func(r *ConfigureRun) {
			r.MountPath, r.WorkingFolder = long, long
			r.Argv = []string{"x"}
			r.Environment = map[string]string{}
			r.VMLocalFolders = []string{}
			r.HomeFiles = []HomeFile{}
		}),
		"configure-run-user-max-ids": runWith(func(r *ConfigureRun) {
			r.GuestUser.UID, r.GuestUser.GID = 65534, 65534
		}),
		"configure-run-env-value-max": runWith(func(r *ConfigureRun) {
			r.Environment = map[string]string{"A": strings.Repeat("x", 2048)}
		}),
		"configure-run-env-64-entries":  runWith(func(r *ConfigureRun) { r.Environment = env64 }),
		"configure-run-argv-64-entries": runWith(func(r *ConfigureRun) { r.Argv = argv64 }),
		"configure-run-argv-max":        runWith(func(r *ConfigureRun) { r.Argv = []string{strings.Repeat("a", 1024)} }),
		"configure-run-argv-newline":    runWith(func(r *ConfigureRun) { r.Argv = []string{"claude", "a\nb"} }),
		"configure-run-local-folders-max-length": runWith(func(r *ConfigureRun) {
			r.VMLocalFolders = []string{strings.Repeat("a", 512)}
		}),
		"configure-run-local-folders-64-entries": runWith(func(r *ConfigureRun) { r.VMLocalFolders = folders64 }),
		"configure-run-home-files-16-files":      runWith(func(r *ConfigureRun) { r.HomeFiles = files16 }),
		"configure-run-home-files-65536-bytes": runWith(func(r *ConfigureRun) {
			r.HomeFiles = []HomeFile{{Path: "a", Mode: "0600", Data: bytes.Repeat([]byte{0x7A}, 65536)}}
		}),
		"configure-run-persist-one":            persistRun("~/.claude"),
		"configure-run-persist-two":            persistRun("~/.claude", "~/.config/aviary"),
		"configure-run-persist-eight":          persistRun("~/d0", "~/d1", "~/d2", "~/d3", "~/d4", "~/d5", "~/d6", "~/d7"),
		"configure-run-persist-long-max":       persistRun("~/" + strings.Repeat("a", 512)),
		"configure-run-persist-unicode":        persistRun("~/caf\u00e9"),
		"configure-run-persist-sibling-prefix": persistRun("~/a", "~/ab"),
		"start-agent":                          startWith(func(*StartAgent) {}),
		"start-agent-pipes":                    startWith(func(s *StartAgent) { s.Stdin, s.Stdout, s.Stderr = "pipe", "pipe", "pipe" }),
		"start-agent-mixed":                    startWith(func(s *StartAgent) { s.Stdout = "pipe" }),
		"start-agent-max": startWith(func(s *StartAgent) {
			s.Columns, s.Rows, s.Term = 65535, 65535, strings.Repeat("x", 64)
		}),
		"start-agent-min":    startWith(func(s *StartAgent) { s.Columns, s.Rows, s.Term = 1, 1, "a" }),
		"signal-term":        Signal{Name: "TERM"},
		"signal-int":         Signal{Name: "INT"},
		"signal-hup":         Signal{Name: "HUP"},
		"signal-quit":        Signal{Name: "QUIT"},
		"signal-kill":        Signal{Name: "KILL"},
		"flush":              Flush{Token: "ck_01"},
		"flush-token-max":    Flush{Token: strings.Repeat("a", 128)},
		"flushed":            Flushed{Token: "ck_01", Frozen: 3, Synced: true},
		"flushed-not-synced": Flushed{Token: "ck_01", Frozen: 0, Synced: false},
		"flushed-frozen-max": Flushed{Token: strings.Repeat("a", 128), Frozen: FrozenMax, Synced: true},
	}
}

type terminalExpectation struct {
	frame TerminalFrame
}

func terminalExpectedValues() map[string]terminalExpectation {
	t := func(f TerminalFrame) terminalExpectation { return terminalExpectation{frame: f} }
	all := make([]byte, 256)
	for i := range all {
		all[i] = byte(i)
	}
	return map[string]terminalExpectation{
		"terminal-data-to-guest":   t(TerminalData{Bytes: []byte("hello\r\n")}),
		"terminal-data-from-guest": t(TerminalData{Bytes: []byte("$ ")}),
		"terminal-data-empty":      t(TerminalData{Bytes: []byte{}}),
		"terminal-data-binary":     t(TerminalData{Bytes: all}),
		"terminal-data-max":        t(TerminalData{Bytes: bytes.Repeat([]byte{0x61}, 65536)}),
		"terminal-resize":          t(TerminalResize{Rows: 24, Columns: 80}),
		"terminal-resize-max":      t(TerminalResize{Rows: 65535, Columns: 65535}),
		"terminal-resize-min":      t(TerminalResize{Rows: 1, Columns: 1}),
		"terminal-signal-hup":      t(TerminalSignal{Number: 1}),
		"terminal-signal-int":      t(TerminalSignal{Number: 2}),
		"terminal-signal-quit":     t(TerminalSignal{Number: 3}),
		"terminal-signal-term":     t(TerminalSignal{Number: 15}),
		"terminal-exit":            t(TerminalExit{Code: 0, Signal: 0}),
		"terminal-exit-code":       t(TerminalExit{Code: 3, Signal: 0}),
		"terminal-exit-signal":     t(TerminalExit{Code: 0, Signal: 9}),
		"terminal-exit-max":        t(TerminalExit{Code: 255, Signal: 64}),
		"terminal-end-of-input":    t(TerminalEndOfInput{}),
		"terminal-stderr":          t(TerminalStderr{Bytes: []byte("oops\n")}),
		"terminal-stderr-empty":    t(TerminalStderr{Bytes: []byte{}}),
		"terminal-stderr-max":      t(TerminalStderr{Bytes: bytes.Repeat([]byte{0x62}, 65536)}),
	}
}

func caseDirection(c fixtureCase) TerminalDirection {
	if c.Direction == "hostToGuest" {
		return ToGuest
	}
	return FromGuest
}

// checkTerminalCase runs one case of the terminal channel: the same value or
// the same refusal as Swift.
func checkTerminalCase(t *testing.T, c fixtureCase, b []byte) {
	t.Helper()
	direction := caseDirection(c)
	switch c.Expect {
	case "refuseFrame":
		var fe *FrameError
		if _, err := DecodeAllTerminal(b); !errors.As(err, &fe) {
			t.Fatalf("want a FrameError, got %v", err)
		}
		d := NewTerminalDecoder()
		var err error
		for i := 0; i < len(b) && err == nil; i++ {
			_, _, err = d.Next(b[i : i+1])
		}
		if err == nil {
			err = d.Finish()
		}
		if !errors.As(err, &fe) {
			t.Fatalf("byte by byte: want a FrameError, got %v", err)
		}
		r := NewTerminalReader(bytes.NewReader(b))
		for err = nil; err == nil; {
			_, err = r.ReadFrame()
		}
		if !errors.As(err, &fe) {
			t.Fatalf("reader: want a FrameError, got %v", err)
		}
	case "refuseMessage":
		frames, err := DecodeAllTerminal(b)
		if err != nil || len(frames) != 1 {
			t.Fatalf("want one frame, got %d, %v", len(frames), err)
		}
		m, err := DecodeTerminalFrame(frames[0], direction)
		var me *MessageError
		if !errors.As(err, &me) {
			t.Fatalf("want a MessageError, got %#v, %v", m, err)
		}
	case "value":
		frames, err := DecodeAllTerminal(b)
		if err != nil || len(frames) != 1 {
			t.Fatalf("want one frame, got %d, %v", len(frames), err)
		}
		m, err := DecodeTerminalFrame(frames[0], direction)
		if err != nil {
			t.Fatalf("decode: %v", err)
		}
		want, ok := terminalExpectedValues()[c.Name]
		if !ok {
			t.Fatalf("no expected value")
		}
		if !reflect.DeepEqual(m, want.frame) {
			t.Errorf("decoded %#v\nwant    %#v", m, want.frame)
		}
		got, err := MarshalTerminalFrame(want.frame, direction)
		if err != nil {
			t.Fatalf("encode: %v", err)
		}
		if !bytes.Equal(got, b) {
			t.Errorf("frames to %x, want %x", got, b)
		}
	default:
		t.Fatalf("unknown expectation %q", c.Expect)
	}
}
