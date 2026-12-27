package proto

import (
	"bytes"
	"errors"
	"strings"
	"testing"
)

func refusedMessage(t *testing.T, m Message, what string) {
	t.Helper()
	err := m.Validate()
	var me *MessageError
	if !errors.As(err, &me) {
		t.Errorf("%s: Validate gave %v, want a MessageError", what, err)
	}
	if _, err := Marshal(m); err == nil {
		t.Errorf("%s: Marshal accepted it", what)
	}
}

// The HomeFilesBytes total of homeFiles has no fixture (it is too large): the limit
// is tested here, at the limit and one byte above it.
func TestHomeFilesTotalLimit(t *testing.T) {
	block := bytes.Repeat([]byte{0x41}, HomeFilesBytes/4)
	run := baseConfigureRun()
	run.HomeFiles = []HomeFile{
		{Path: "a", Mode: "0600", Data: block}, {Path: "b", Mode: "0600", Data: block},
		{Path: "c", Mode: "0600", Data: block}, {Path: "d", Mode: "0600", Data: block},
	}
	framed, err := MarshalFrame(run)
	if err != nil {
		t.Fatalf("the limit itself: %v", err)
	}
	if len(framed) > HeaderLength+MaxPayload-MessageRoom {
		t.Errorf("the largest home files take %d bytes, the frame has no room", len(framed))
	}
	frames, err := DecodeAll(framed)
	if err != nil || len(frames) != 1 {
		t.Fatalf("frames: %v", err)
	}
	back, err := DecodeHostControlFrame(frames[0])
	if err != nil {
		t.Fatalf("decode at the limit: %v", err)
	}
	if got := back.(ConfigureRun).HomeFiles; len(got) != 4 || !bytes.Equal(got[3].Data, block) {
		t.Errorf("the home files did not come back")
	}
	run.HomeFiles[3].Data = append(bytes.Clone(block), 0x41)
	refusedMessage(t, run, "one byte above the total")

	// A message built by hand on the wire is refused the same way.
	payload, err := Marshal(baseConfigureRun())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := DecodeHostControl(payload); err != nil {
		t.Fatal(err)
	}
	over := baseConfigureRun()
	over.HomeFiles = []HomeFile{{Path: "a", Mode: "0600", Data: bytes.Repeat([]byte{1}, HomeFilesBytes+1)}}
	data := over.members()
	data["type"] = stringValue("configureRun")
	wire, err := encodeCanonical(objectValue(data))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := DecodeHostControl(wire); err == nil {
		t.Error("the decoder took more than HomeFilesBytes of home files")
	}
}

func TestConfigureRunRefusals(t *testing.T) {
	cases := map[string]func(*ConfigureRun){
		"uid 0 (root)":             func(r *ConfigureRun) { r.GuestUser.UID = 0 },
		"gid 0":                    func(r *ConfigureRun) { r.GuestUser.GID = 0 },
		"uid 65535":                func(r *ConfigureRun) { r.GuestUser.UID = 65535 },
		"negative uid":             func(r *ConfigureRun) { r.GuestUser.UID = -1 },
		"user name with a colon":   func(r *ConfigureRun) { r.GuestUser.Name = "a:b" },
		"user name with a newline": func(r *ConfigureRun) { r.GuestUser.Name = "agent\n0" },
		"user name in capitals":    func(r *ConfigureRun) { r.GuestUser.Name = "Agent" },
		"user name too long":       func(r *ConfigureRun) { r.GuestUser.Name = strings.Repeat("a", 33) },
		"home is the root":         func(r *ConfigureRun) { r.GuestUser.Home = "/" },
		"home with ..":             func(r *ConfigureRun) { r.GuestUser.Home = "/home/../root" },
		"mount path is the root":   func(r *ConfigureRun) { r.MountPath, r.WorkingFolder = "/", "/" },
		"mount path with ..":       func(r *ConfigureRun) { r.MountPath = "/a/../b" },
		"mount path with //":       func(r *ConfigureRun) { r.MountPath = "/a//b" },
		"mount path with a slash at the end": func(r *ConfigureRun) {
			r.MountPath = "/Users/dev/projects/demo/"
		},
		"mount path with a NUL":     func(r *ConfigureRun) { r.MountPath = "/a\x00b" },
		"mount path with a newline": func(r *ConfigureRun) { r.MountPath = "/a\nb" },
		"mount path too long":       func(r *ConfigureRun) { r.MountPath = "/" + strings.Repeat("a", 4096) },
		"working folder outside":    func(r *ConfigureRun) { r.WorkingFolder = "/etc" },
		"working folder is a sibling by prefix": func(r *ConfigureRun) {
			r.WorkingFolder = r.MountPath + "x"
		},
		"working folder above":     func(r *ConfigureRun) { r.WorkingFolder = "/Users/dev/projects" },
		"working folder with ..":   func(r *ConfigureRun) { r.WorkingFolder = r.MountPath + "/../other" },
		"other filesystem mode":    func(r *ConfigureRun) { r.FilesystemMode = "shared" },
		"other share tag":          func(r *ConfigureRun) { r.ShareTag = "other" },
		"other workspace subpath":  func(r *ConfigureRun) { r.WorkspaceSubpath = "." },
		"empty run id":             func(r *ConfigureRun) { r.RunID = "" },
		"empty argv":               func(r *ConfigureRun) { r.Argv = []string{} },
		"empty program":            func(r *ConfigureRun) { r.Argv = []string{"", "x"} },
		"65 arguments":             func(r *ConfigureRun) { r.Argv = make([]string, 65) },
		"argument with a NUL":      func(r *ConfigureRun) { r.Argv = []string{"a\x00b"} },
		"argument too long":        func(r *ConfigureRun) { r.Argv = []string{strings.Repeat("a", 1025)} },
		"environment name is bad":  func(r *ConfigureRun) { r.Environment = map[string]string{"A=B": "x"} },
		"environment value breaks": func(r *ConfigureRun) { r.Environment = map[string]string{"A": "x\ny"} },
		"folder with ..":           func(r *ConfigureRun) { r.VMLocalFolders = []string{"../node_modules"} },
		"folder is absolute":       func(r *ConfigureRun) { r.VMLocalFolders = []string{"/node_modules"} },
		"folder twice":             func(r *ConfigureRun) { r.VMLocalFolders = []string{"a", "a"} },
		"65 folders": func(r *ConfigureRun) {
			r.VMLocalFolders = make([]string, 65)
			for i := range r.VMLocalFolders {
				r.VMLocalFolders[i] = strings.Repeat("a", i+1)
			}
		},
		"home file path with ..":   func(r *ConfigureRun) { r.HomeFiles[0].Path = "../../etc/cron.d/x" },
		"home file path absolute":  func(r *ConfigureRun) { r.HomeFiles[0].Path = "/etc/passwd" },
		"home file path ends in /": func(r *ConfigureRun) { r.HomeFiles[0].Path = "a/" },
		"home file path with ./":   func(r *ConfigureRun) { r.HomeFiles[0].Path = "./a" },
		"home file path twice":     func(r *ConfigureRun) { r.HomeFiles[1].Path = r.HomeFiles[0].Path },
		"17 home files": func(r *ConfigureRun) {
			r.HomeFiles = nil
			for i := range 17 {
				r.HomeFiles = append(r.HomeFiles, HomeFile{Path: strings.Repeat("f", i+1), Mode: "0600"})
			}
		},
	}
	for _, mode := range []string{"4755", "2755", "1777", "6755", "0800", "600", "00600", "", "0 00", "0o44"} {
		cases["home file mode "+mode] = func(r *ConfigureRun) { r.HomeFiles[0].Mode = mode }
	}
	for name, change := range cases {
		run := baseConfigureRun()
		change(&run)
		refusedMessage(t, run, name)
	}
	if err := baseConfigureRun().Validate(); err != nil {
		t.Fatalf("the base message is refused: %v", err)
	}
}

func TestStartAgentSignalAndExitedRefusals(t *testing.T) {
	for name, s := range map[string]StartAgent{
		"0 rows":      startWith(func(s *StartAgent) { s.Rows = 0 }),
		"0 columns":   startWith(func(s *StartAgent) { s.Columns = 0 }),
		"65536 rows":  startWith(func(s *StartAgent) { s.Rows = 65536 }),
		"long term":   startWith(func(s *StartAgent) { s.Term = strings.Repeat("x", 65) }),
		"empty term":  startWith(func(s *StartAgent) { s.Term = "" }),
		"term escape": startWith(func(s *StartAgent) { s.Term = "x\x1b[" }),
		"bad stdin":   startWith(func(s *StartAgent) { s.Stdin = "file" }),
		"bad stdout":  startWith(func(s *StartAgent) { s.Stdout = "" }),
		"bad stderr":  startWith(func(s *StartAgent) { s.Stderr = "TTY" }),
	} {
		refusedMessage(t, s, name)
	}
	for _, name := range []string{"", "term", "USR1", "9", "KILL "} {
		refusedMessage(t, Signal{Name: name}, "signal "+name)
	}
	for _, e := range []AgentExited{{Code: 256}, {Code: -1}, {Signal: 65}, {Signal: -1}} {
		refusedMessage(t, e, "agentExited")
	}
}

func TestRunMessagesTravelOneWay(t *testing.T) {
	for _, m := range []Message{baseConfigureRun(), startWith(func(*StartAgent) {}), Signal{Name: "TERM"}} {
		payload, err := Marshal(m)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := DecodeGuestControl(payload); err == nil {
			t.Errorf("the host accepted %s from the guest", m.Type())
		}
		if _, err := DecodeHostControl(payload); err != nil {
			t.Errorf("%s: %v", m.Type(), err)
		}
	}
	payload, err := Marshal(AgentExited{Code: 1})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := DecodeHostControl(payload); err == nil {
		t.Error("the guest accepted agentExited from the host")
	}
}

func TestBase64MustBeCanonical(t *testing.T) {
	run := baseConfigureRun()
	payload, err := Marshal(run)
	if err != nil {
		t.Fatal(err)
	}
	// "e30K" is "{}\n"; each bad form decodes to something but is not the
	// one canonical text.
	good := `{"data":"eyJ0aGVtZSI6ImRhcmsifQo=","mode":"0600","path":".claude.json"}`
	if !bytes.Contains(payload, []byte(good)) {
		t.Fatalf("the base message does not hold %s", good)
	}
	for _, bad := range []string{
		`eyJ0aGVtZSI6ImRhcmsifQo`,    // no padding
		`eyJ0aGVtZSI6ImRhcmsifQp=`,   // stray low bits
		`eyJ0aGVtZSI6\nImRhcmsifQo=`, // line break (a JSON escape)
		`eyJ0aGVtZSI6ImRhcmsifQo=\n`, // trailing line break
		`eyJ0aGVtZSI6ImRhcmsifQo-`,   // URL alphabet
		` eyJ0aGVtZSI6ImRhcmsifQo=`,  // a space
	} {
		altered := bytes.Replace(payload, []byte("eyJ0aGVtZSI6ImRhcmsifQo="), []byte(bad), 1)
		if _, err := DecodeHostControl(altered); err == nil {
			t.Errorf("the decoder took base64 %q", bad)
		}
	}
}

func TestTerminalFrameRules(t *testing.T) {
	// KILL never travels in a terminal frame, on either side.
	if _, err := EncodeTerminalFrame(TerminalSignal{Number: SIGKILL}, ToGuest); err == nil {
		t.Error("encoded a KILL frame")
	}
	if _, err := DecodeTerminalFrame(Frame{Type: TerminalTypeSignal, Payload: []byte{9}}, ToGuest); err == nil {
		t.Error("decoded a KILL frame")
	}
	// Every frame kind in every direction: allowed or refused as the table says.
	toGuest := []TerminalFrame{TerminalResize{Rows: 1, Columns: 1}, TerminalSignal{Number: 15}, TerminalEndOfInput{}}
	fromGuest := []TerminalFrame{TerminalExit{}, TerminalStderr{Bytes: []byte("x")}}
	both := []TerminalFrame{TerminalData{Bytes: []byte("x")}}
	for _, m := range toGuest {
		if _, err := EncodeTerminalFrame(m, ToGuest); err != nil {
			t.Errorf("%T to the guest: %v", m, err)
		}
		if _, err := EncodeTerminalFrame(m, FromGuest); err == nil {
			t.Errorf("%T from the guest was accepted", m)
		}
	}
	for _, m := range fromGuest {
		if _, err := EncodeTerminalFrame(m, FromGuest); err != nil {
			t.Errorf("%T from the guest: %v", m, err)
		}
		if _, err := EncodeTerminalFrame(m, ToGuest); err == nil {
			t.Errorf("%T to the guest was accepted", m)
		}
	}
	for _, m := range both {
		for _, d := range []TerminalDirection{ToGuest, FromGuest} {
			if _, err := EncodeTerminalFrame(m, d); err != nil {
				t.Errorf("%T %v: %v", m, d, err)
			}
		}
	}
	// A payload one byte over the limit is refused by the encoder and by the
	// decoder's header check.
	big := TerminalData{Bytes: make([]byte, TerminalPayloadBytes+1)}
	if _, err := MarshalTerminalFrame(big, ToGuest); err == nil {
		t.Error("encoded a data frame over the limit")
	}
	header := []byte{0, 1, 0, 1, TerminalTypeData}
	var fe *FrameError
	if _, _, err := NewTerminalDecoder().Next(header); !errors.As(err, &fe) {
		t.Errorf("the decoder took a length over the limit: %v", err)
	}
	// A control-channel frame type is not a terminal type, and a JSON frame
	// type 0x01 is a data frame there: the channels do not mix by accident.
	if _, err := DecodeAllTerminal([]byte{0, 0, 0, 0, 0x07}); !errors.As(err, &fe) {
		t.Errorf("type 7: %v", err)
	}
	// A decoded data frame does not alias the decoder's buffer.
	f := Frame{Type: TerminalTypeData, Payload: []byte("abc")}
	m, err := DecodeTerminalFrame(f, ToGuest)
	if err != nil {
		t.Fatal(err)
	}
	f.Payload[0] = 'z'
	if string(m.(TerminalData).Bytes) != "abc" {
		t.Error("the decoded bytes share the frame's memory")
	}
}

func TestSignalNumbers(t *testing.T) {
	for name, want := range map[string]int{"HUP": 1, "INT": 2, "QUIT": 3, "KILL": 9, "TERM": 15} {
		if got, ok := SignalNumber(name); !ok || got != want {
			t.Errorf("%s is %d, %v", name, got, ok)
		}
	}
	if _, ok := SignalNumber("USR1"); ok {
		t.Error("USR1 is not a protocol signal")
	}
}

// flush and flushed: what the writer refuses, and the direction rule. The
// fixtures cover what the reader refuses.
func TestFlushLimits(t *testing.T) {
	long := strings.Repeat("a", IdentifierBytes+1)
	refusedMessage(t, Flush{Token: long}, "flush with a 129-byte token")
	refusedMessage(t, Flush{}, "flush with no token")
	refusedMessage(t, Flush{Token: "a/b"}, "flush with a slash")
	refusedMessage(t, Flushed{Token: long, Frozen: 1}, "flushed with a 129-byte token")
	refusedMessage(t, Flushed{Token: "t", Frozen: -1}, "flushed with a negative frozen")
	refusedMessage(t, Flushed{Token: "t", Frozen: FrozenMax + 1}, "flushed above FrozenMax")

	b, err := Marshal(Flushed{Token: "t", Frozen: 2, Synced: false})
	if err != nil || string(b) != `{"frozen":2,"synced":false,"token":"t","type":"flushed"}` {
		t.Fatalf("flushed encodes to %s, %v", b, err)
	}
	if _, err := DecodeHostControl(b); !isMessageError(err) {
		t.Errorf("the host direction accepted flushed: %v", err)
	}
	m, err := DecodeGuestControl(b)
	if err != nil || m != (Flushed{Token: "t", Frozen: 2}) {
		t.Errorf("flushed decodes to %#v, %v", m, err)
	}
	f, err := Marshal(Flush{Token: "t"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := DecodeGuestControl(f); !isMessageError(err) {
		t.Errorf("the guest direction accepted flush: %v", err)
	}
	// A large frozen as a JSON number beyond the safe range is refused by the
	// reader, not cut down.
	if _, err := DecodeGuestControl([]byte(`{"frozen":1e300,"synced":true,"token":"t","type":"flushed"}`)); err == nil {
		t.Error("frozen 1e300 was accepted")
	}
}
