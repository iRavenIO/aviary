package proto

import (
	"bytes"
	"errors"
	"reflect"
	"strconv"
	"strings"
	"testing"
)

func isMessageError(err error) bool {
	var me *MessageError
	return errors.As(err, &me)
}

func TestUnknownMessageTypeAndFieldAreRefused(t *testing.T) {
	for _, text := range []string{
		`{"type":"reboot"}`,
		`{"type":"heartbeat","sequence":1,"time":2,"extra":3}`,
		`{"type":"ready","x":null}`,
		`{"type":"configureRun","runId":"run_1"}`,
		`{"type":"collectManifest","x":1}`,
		`{"type":"ack","sequence":1,"Sequence":1}`,
	} {
		if _, err := DecodeGuestControl([]byte(text)); !isMessageError(err) {
			t.Errorf("guest control accepted %s: %v", text, err)
		}
		if _, err := DecodeHostControl([]byte(text)); !isMessageError(err) {
			t.Errorf("host control accepted %s: %v", text, err)
		}
		if _, err := DecodeGuestEvent([]byte(text)); !isMessageError(err) {
			t.Errorf("events accepted %s: %v", text, err)
		}
		if _, err := DecodeAck([]byte(text)); !isMessageError(err) {
			t.Errorf("ack accepted %s: %v", text, err)
		}
	}
}

func TestRunVMMessagesAreRefusedInM1(t *testing.T) {
	for _, typ := range []string{
		// flush and flushed are known since protocol 2; without their fields
		// they are still refused.
		"agentExited", "flushed", "sensorState", "configureRun", "startAgent", "signal", "flush",
	} {
		payload := []byte(`{"type":"` + typ + `"}`)
		if _, err := DecodeGuestControl(payload); !isMessageError(err) {
			t.Errorf("guest control accepted %s", typ)
		}
		if _, err := DecodeHostControl(payload); !isMessageError(err) {
			t.Errorf("host control accepted %s", typ)
		}
	}
	// collectState and restoreState are host messages since M2b: the guest
	// sends neither.
	for _, typ := range []string{"collectState", "restoreState"} {
		if _, err := DecodeGuestControl([]byte(`{"type":"` + typ + `"}`)); !isMessageError(err) {
			t.Errorf("guest control accepted %s", typ)
		}
	}
}

// Go's encoding/json would accept each of these. The strict reader refuses
// them all.
func TestWhatEncodingJSONWouldAccept(t *testing.T) {
	for _, text := range []string{
		`{"type":"heartbeat","SEQUENCE":1,"time":2}`,              // case-insensitive name
		`{"TYPE":"ready"}`,                                        // case-insensitive type
		`{"type":"heartbeat","sequence":1,"sequence":1,"time":2}`, // duplicate name
		"{\"type\":\"status\",\"state\":\"id\xfele\"}",            // invalid UTF-8
		`{"type":"status","state":"id\udc00le"}`,                  // lone low surrogate
		`{"type":"heartbeat","sequence":1.0,"time":2}`,            // fraction
		`{"type":"heartbeat","sequence":1E2,"time":2}`,            // exponent
	} {
		if _, err := DecodeGuestControl([]byte(text)); !isMessageError(err) {
			t.Errorf("accepted %s: %v", text, err)
		}
	}
}

func TestAnyValidJSONIsRead(t *testing.T) {
	text := " {\r\n \"time\" : 7 ,\t\"type\":\"heartbeat\", \"sequence\":-0 }\n"
	m, err := DecodeGuestControl([]byte(text))
	if err != nil {
		t.Fatal(err)
	}
	if m != (Heartbeat{Sequence: 0, Time: 7}) {
		t.Fatalf("%#v", m)
	}
	out, err := Marshal(m)
	if err != nil || string(out) != `{"sequence":0,"time":7,"type":"heartbeat"}` {
		t.Fatalf("%s, %v", out, err)
	}
}

func TestEscapesAreRead(t *testing.T) {
	m, err := DecodeHostControl([]byte(`{"type":"cleanImage","projectPath":"/a🐦\/b"}`))
	if err != nil || m != (CleanImage{ProjectPath: "/a\U0001F426/b"}) {
		t.Fatalf("%#v, %v", m, err)
	}
	m, err = DecodeHostControl([]byte(`{"type":"cleanImage","projectPath":"/a\uD83D\udc26\u00E9\"\\\b\f\n\r\t"}`))
	if err != nil || m != (CleanImage{ProjectPath: "/a\U0001F426\u00e9\"\\\b\f\n\r\t"}) {
		t.Fatalf("%#v, %v", m, err)
	}
	// A high surrogate followed by something other than a low one.
	for _, text := range []string{
		`{"type":"cleanImage","projectPath":"/\ud83d"}`,
		`{"type":"cleanImage","projectPath":"/\ud83dA"}`,
		`{"type":"cleanImage","projectPath":"/\ud83dx"}`,
		`{"type":"cleanImage","projectPath":"/\u12"}`,
		`{"type":"cleanImage","projectPath":"/\u12G4"}`,
	} {
		if _, err := DecodeHostControl([]byte(text)); !isMessageError(err) {
			t.Errorf("accepted %s", text)
		}
	}
}

func TestCanonicalWriting(t *testing.T) {
	// No HTML escapes, no escapes beyond ASCII, lowercase hex for controls,
	// "/" as it is.
	m := ProvisionStep{Index: 0, Name: "<a&b> \u00e9 \u2028", Script: "a/b\u001f\u007f", TimeoutMs: 1}
	out, err := Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	want := `{"index":0,"name":"<a&b> ` + "\u00e9 \u2028" + `","script":"a/b\u001f` + "\u007f" +
		`","timeoutMs":1,"type":"provisionStep"}`
	if string(out) != want {
		t.Fatalf("\n%s\nwant\n%s", out, want)
	}
	// Names sort by UTF-16 code units: U+10000 (D800 DC00) before U+FFFF.
	v := objectValue(map[string]value{"\uffff": intValue(1), "\U00010000": intValue(2), "a": intValue(3)})
	got, err := encodeCanonical(v)
	if err != nil || string(got) != "{\"a\":3,\"\U00010000\":2,\"\uffff\":1}" {
		t.Fatalf("%s, %v", got, err)
	}
	// Environment names come out sorted.
	cb := ConfigureBuild{BuildID: "b", Environment: map[string]string{"Z": "1", "A": "2", "_m": "3"}}
	out, err = Marshal(cb)
	if err != nil || string(out) !=
		`{"buildId":"b","caCertificate":"","environment":{"A":"2","Z":"1","_m":"3"},"type":"configureBuild"}` {
		t.Fatalf("%s, %v", out, err)
	}
	// Nil lists and maps are written as empty ones.
	out, err = Marshal(Manifest{})
	if err != nil || string(out) != `{"packages":[],"runtimeVersions":[],"setuidFiles":[],"type":"manifest"}` {
		t.Fatalf("%s, %v", out, err)
	}
	if _, err := encodeCanonical(intValue(MaxSafeInteger + 1)); err == nil {
		t.Fatal("an unsafe integer was written")
	}
}

func TestNestingLimit(t *testing.T) {
	// The object is depth 1, so seven lists inside it reach the limit of 8.
	nested := func(lists int) []byte {
		return []byte(`{"type":"ready","x":` + strings.Repeat("[", lists) + strings.Repeat("]", lists) + `}`)
	}
	if _, err := parseMessage(nested(7), "test"); err != nil {
		t.Fatalf("depth 8 refused: %v", err)
	}
	if _, err := parseMessage(nested(8), "test"); !isMessageError(err) {
		t.Fatalf("depth 9 accepted: %v", err)
	}
	// A scalar at depth 9 is not a container and is accepted.
	deepScalar := []byte(`{"x":` + strings.Repeat("[", 7) + "1" + strings.Repeat("]", 7) + `}`)
	if _, err := parseMessage(deepScalar, "test"); err != nil {
		t.Fatalf("scalar inside depth 8 refused: %v", err)
	}
}

func TestValueCountLimit(t *testing.T) {
	// The list itself is one value, so JSONValues - 1 elements fit.
	list := func(n int) []byte {
		return []byte("[" + strings.TrimSuffix(strings.Repeat("0,", n), ",") + "]")
	}
	if _, err := parseMessage(list(JSONValues-1), "test"); err != nil {
		t.Fatalf("refused: %v", err)
	}
	if _, err := parseMessage(list(JSONValues), "test"); !isMessageError(err) {
		t.Fatalf("accepted: %v", err)
	}
}

func TestNumbers(t *testing.T) {
	for text, want := range map[string]int64{
		"0": 0, "-0": 0, "7": 7, "-1": -1, "9007199254740991": MaxSafeInteger,
		"-9007199254740991": -MaxSafeInteger,
	} {
		v, err := parseMessage([]byte(text), "test")
		if err != nil || v.kind != kindInteger || v.n != want {
			t.Errorf("%s: %v, %v", text, v, err)
		}
	}
	for _, text := range []string{
		"-", "--1", "01", "-01", "00", "1.", "1.0", "1e1", "1E1", "+1", "9007199254740992",
		"-9007199254740992", "99999999999999999", "123456789012345678901234567890", ".5",
	} {
		if _, err := parseMessage([]byte(text), "test"); !isMessageError(err) {
			t.Errorf("%s accepted", text)
		}
	}
}

func TestLiteralsAndStructure(t *testing.T) {
	for _, text := range []string{"true", "false", "null", "[]", "{}", `""`, " [ 1 , [ ] , { } ] "} {
		if _, err := parseMessage([]byte(text), "test"); err != nil {
			t.Errorf("%q refused: %v", text, err)
		}
	}
	for _, text := range []string{
		"", " ", "tru", "nul", "truex", "[1,]", "[,1]", "{,}", `{"a"}`, `{"a":}`, `{"a" 1}`,
		`{1:1}`, "[1 2]", `"abc`, "\"a\x00\"", "\"a\x1f\"", "\xef\xbb\xbf{}", "{}\x00", "{} {}",
		// Invalid UTF-8 in a value and in a name: a stray byte, a surrogate,
		// an overlong form, a cut sequence, beyond U+10FFFF.
		"\"\xff\"", "\"\xed\xa0\x80\"", "\"\xc0\xaf\"", "\"\xc3\"", "\"\xf4\x90\x80\x80\"",
		"{\"\xff\":1}", "\"\xc3\\u00a9\"",
	} {
		if _, err := parseMessage([]byte(text), "test"); !isMessageError(err) {
			t.Errorf("%q accepted", text)
		}
	}
}

func TestEncodingRefusesInvalidValues(t *testing.T) {
	for _, m := range []Message{
		Hello{ProtocolNumber: 0, GuestVersion: "1", OS: "x"},
		Hello{ProtocolNumber: 1, GuestVersion: "", OS: "x"},
		Hello{ProtocolNumber: 1, GuestVersion: "1", OS: "x", BootTime: -1},
		Hello{ProtocolNumber: 1, GuestVersion: "1", OS: "x", ImageID: "a/b"},
		Hello{ProtocolNumber: 1, GuestVersion: "1", OS: "\xff"},
		Status{State: ""},
		Status{State: "1idle"},
		Heartbeat{Sequence: -1},
		Heartbeat{Sequence: MaxSafeInteger + 1},
		StepResult{Index: 0, ExitCode: 300},
		StepResult{Index: -1},
		StepResult{Index: 0, LastEventSequence: -1},
		StepResult{Index: 0, LastEventSequence: MaxSafeInteger + 1},
		Manifest{SetuidFiles: []SetuidFile{{Path: "x", Mode: "4755"}}},
		Manifest{SetuidFiles: []SetuidFile{{Path: "/x", Mode: "0755"}}},
		Manifest{SetuidFiles: []SetuidFile{{Path: "/x", Mode: "755"}}},
		Manifest{Packages: []ManifestPackage{{Name: "a", Version: "", Architecture: "arm64"}}},
		Manifest{Packages: []ManifestPackage{{Name: "a", Version: "1", Architecture: ""}}},
		Manifest{RuntimeVersions: []ManifestEntry{{Name: "a\nb", Version: "1"}}},
		ConfigureBuild{BuildID: ""},
		ConfigureBuild{BuildID: "b", Environment: map[string]string{"A=B": "c"}},
		ConfigureBuild{BuildID: "b", Environment: map[string]string{"A": "c\x00"}},
		ConfigureBuild{BuildID: "b", CACertificate: "\x00"},
		ProvisionStep{Index: 0, Name: "n", Script: "s", TimeoutMs: 0},
		ProvisionStep{Index: 0, Name: "n", Script: "s", TimeoutMs: TimeoutMsMax + 1},
		ProvisionStep{Index: 0, Name: "n", Script: "\xc0\xaf", TimeoutMs: 1},
		CleanImage{ProjectPath: "relative"},
		StepOutput{Sequence: 0, Stream: StreamStdout, Data: []byte{1}},
		StepOutput{Sequence: 1, Stream: "stdin", Data: []byte{1}},
		StepOutput{Sequence: 1, Stream: StreamStdout},
		Ack{Sequence: -1},
	} {
		if _, err := Marshal(m); !isMessageError(err) {
			t.Errorf("%#v encoded: %v", m, err)
		}
	}
}

func TestStringLimits(t *testing.T) {
	status := func(n int) Status { return Status{State: strings.Repeat("a", n)} }
	if err := status(StateBytes).Validate(); err != nil {
		t.Fatal(err)
	}
	if err := status(StateBytes + 1).Validate(); !isMessageError(err) {
		t.Fatal("65 bytes accepted")
	}
	// Lengths count UTF-8 bytes: 128 bytes of "\u00e9" are 64 characters.
	h := fixtureHello
	h.OS = strings.Repeat("\u00e9", OSBytes/2)
	if err := h.Validate(); err != nil {
		t.Fatal(err)
	}
	h.OS += "x"
	if err := h.Validate(); !isMessageError(err) {
		t.Fatal("257 bytes accepted")
	}
	// C1 controls and DEL are refused on a single line, other characters
	// beyond ASCII are not.
	for _, r := range []rune{0x7F, 0x80, 0x9F} {
		h := fixtureHello
		h.OS = "a" + string(r)
		if err := h.Validate(); !isMessageError(err) {
			t.Errorf("U+%04X accepted", r)
		}
	}
	h = fixtureHello
	h.OS = "a\u00a0\u2028\U0001F426"
	if err := h.Validate(); err != nil {
		t.Fatal(err)
	}
}

func TestScriptLengthLimit(t *testing.T) {
	step := func(n int) ProvisionStep {
		return ProvisionStep{Index: 0, Name: "n", Script: strings.Repeat("x", n), TimeoutMs: 1_800_000}
	}
	longest := step(ScriptBytes)
	f := frameOf(t, longest)
	m, err := DecodeHostControlFrame(f)
	if err != nil || !reflect.DeepEqual(m, longest) {
		t.Fatalf("%v", err)
	}
	if _, err := Marshal(step(ScriptBytes + 1)); !isMessageError(err) {
		t.Fatal("too long a script was encoded")
	}
}

func frameOf(t *testing.T, m Message) Frame {
	t.Helper()
	b, err := MarshalFrame(m)
	if err != nil {
		t.Fatal(err)
	}
	frames, err := DecodeAll(b)
	if err != nil || len(frames) != 1 {
		t.Fatalf("%d frames, %v", len(frames), err)
	}
	return frames[0]
}

func TestStepOutputLimit(t *testing.T) {
	event := func(n int) StepOutput {
		return StepOutput{Sequence: 1, Index: 0, Stream: StreamStderr, Data: []byte(strings.Repeat("\xff", n))}
	}
	largest := event(StepOutputBytes)
	m, err := DecodeGuestEventFrame(frameOf(t, largest))
	if err != nil || !reflect.DeepEqual(m, largest) {
		t.Fatalf("%v", err)
	}
	if _, err := Marshal(event(StepOutputBytes + 1)); !isMessageError(err) {
		t.Fatal("too large a chunk was encoded")
	}
	if _, err := Marshal(event(0)); !isMessageError(err) {
		t.Fatal("an empty chunk was encoded")
	}
	// Base64 text longer than the largest chunk is refused before decoding.
	long := strings.Repeat("A", (StepOutputBytes+2)/3*4+4)
	payload := `{"data":"` + long + `","index":0,"sequence":1,"stream":"stdout","type":"stepOutput"}`
	if _, err := DecodeGuestEvent([]byte(payload)); !isMessageError(err) {
		t.Fatal("too long base64 accepted")
	}
}

func TestEnvironmentLimit(t *testing.T) {
	build := func(n int) ConfigureBuild {
		env := map[string]string{}
		for i := range n {
			env["V"+strconv.Itoa(i)] = "x"
		}
		return ConfigureBuild{BuildID: "build_1", Environment: env}
	}
	full := build(EnvironmentEntries)
	m, err := DecodeHostControlFrame(frameOf(t, full))
	if err != nil || !reflect.DeepEqual(m, full) {
		t.Fatalf("%v", err)
	}
	if _, err := Marshal(build(EnvironmentEntries + 1)); !isMessageError(err) {
		t.Fatal("too many entries encoded")
	}
	// The same on decode, before any value is read.
	var b strings.Builder
	b.WriteString(`{"type":"configureBuild","buildId":"b","caCertificate":"","environment":{`)
	for i := range EnvironmentEntries + 1 {
		if i > 0 {
			b.WriteString(",")
		}
		b.WriteString(`"V` + strconv.Itoa(i) + `":"x"`)
	}
	b.WriteString("}}")
	if _, err := DecodeHostControl([]byte(b.String())); !isMessageError(err) {
		t.Fatal("too many entries decoded")
	}
}

func TestLargeManifestFitsInAFrame(t *testing.T) {
	packages := make([]ManifestPackage, 0, Packages)
	for i := range Packages {
		packages = append(packages, ManifestPackage{
			Name: "package-" + strconv.Itoa(i), Version: "1.2.3-4ubuntu5", Architecture: "arm64",
		})
	}
	m := Manifest{
		Packages: packages, RuntimeVersions: []ManifestEntry{},
		SetuidFiles: []SetuidFile{{Path: "/usr/bin/su", Mode: "4755"}},
	}
	got, err := DecodeGuestControlFrame(frameOf(t, m))
	if err != nil || !reflect.DeepEqual(got, m) {
		t.Fatalf("%v", err)
	}
	// One entry too many is refused on decode.
	over := make([]value, Packages+1)
	for i := range over {
		over[i] = intValue(0)
	}
	f := &fields{m: map[string]value{"packages": arrayValue(over)}, context: "test"}
	if f.packages("packages", Packages); !isMessageError(f.err) {
		t.Fatal("too many packages read")
	}
}

func TestErrorMessagesDoNotEchoLongPeerText(t *testing.T) {
	long := strings.Repeat("A", 10_000)
	_, err := DecodeGuestControl([]byte(`{"type":"` + long + `"}`))
	if err == nil {
		t.Fatal("an unknown type was accepted")
	}
	if len(err.Error()) >= 300 {
		t.Fatalf("message of %d bytes", len(err.Error()))
	}
	_, err = DecodeGuestControl([]byte(`{"type":"ready","` + long + `":1}`))
	if err == nil || len(err.Error()) >= 300 {
		t.Fatalf("%v", err)
	}
}

// R22-1: the largest valid message of each type, with every field at its
// limit and made of the characters that grow most under the JSON escapes,
// fits in one frame with MessageRoom to spare.
func TestEveryValidMessageFitsAFrameWithRoom(t *testing.T) {
	const control = "\x01" // 6 bytes as \u0001
	const quote = `"`      // 2 bytes as \"
	rep := strings.Repeat
	field := rep(quote, ManifestFieldBytes)
	m := Manifest{RuntimeVersions: []ManifestEntry{}, SetuidFiles: []SetuidFile{}}
	for range Packages {
		m.Packages = append(m.Packages, ManifestPackage{Name: field, Version: field, Architecture: rep("a", ArchitectureBytes)})
	}
	for range RuntimeVersions {
		m.RuntimeVersions = append(m.RuntimeVersions, ManifestEntry{Name: field, Version: field})
	}
	for range SetuidFiles {
		m.SetuidFiles = append(m.SetuidFiles, SetuidFile{Path: "/" + rep(control, SetuidPathBytes-1), Mode: "6755"})
	}
	env := map[string]string{}
	for i := range EnvironmentEntries {
		head := "V" + strconv.Itoa(i) + "_"
		env[head+rep("X", EnvironmentNameBytes-len(head))] = rep(control, EnvironmentValueBytes)
	}
	top := MaxSafeInteger
	messages := []Message{
		Hello{
			ProtocolNumber: ProtocolNumberMax, GuestVersion: rep(quote, VersionBytes), OS: rep(quote, OSBytes),
			BootTime: top, ImageID: rep("i", IdentifierBytes), GuestInstanceID: rep("g", IdentifierBytes), NextAnswer: top,
		},
		Ready{},
		Status{State: rep("s", StateBytes)},
		Heartbeat{Sequence: top, Time: top},
		StepResult{Index: StepIndexMax, ExitCode: -1, DurationMs: top, LastEventSequence: top},
		m,
		ConfigureBuild{BuildID: rep("b", IdentifierBytes), CACertificate: rep(control, CACertificateBytes), Environment: env},
		ProvisionStep{Index: StepIndexMax, Name: rep(quote, StepNameBytes), Script: rep(control, ScriptBytes), TimeoutMs: TimeoutMsMax},
		CollectManifest{},
		CleanImage{ProjectPath: "/" + rep(control, PathBytes-1)},
		Poweroff{},
		StepOutput{Sequence: top, Index: StepIndexMax, Stream: StreamStderr, Data: bytes.Repeat([]byte{0xFF}, StepOutputBytes)},
		Ack{Sequence: top},
	}
	for _, msg := range messages {
		payload, err := Marshal(msg)
		if err != nil {
			t.Fatalf("%s: %v", msg.Type(), err)
		}
		if len(payload) > MaxPayload-MessageRoom {
			t.Errorf("%s is %d bytes, more than %d", msg.Type(), len(payload), MaxPayload-MessageRoom)
		}
		if _, err := MarshalFrame(msg); err != nil {
			t.Errorf("%s: %v", msg.Type(), err)
		}
	}
}

// R22-1: one entry or one byte beyond each limit the worst case counts on is
// refused.
func TestTheLimitsTheWorstCaseCountsOnAreEnforced(t *testing.T) {
	rep := strings.Repeat
	pkg := ManifestPackage{Name: "bash", Version: "5.2", Architecture: "arm64"}
	su := SetuidFile{Path: "/usr/bin/su", Mode: "4755"}
	manifest := func(change func(m *Manifest)) Manifest {
		m := Manifest{Packages: []ManifestPackage{pkg}, RuntimeVersions: []ManifestEntry{}, SetuidFiles: []SetuidFile{su}}
		change(&m)
		return m
	}
	refused := []Message{
		manifest(func(m *Manifest) { m.Packages = make([]ManifestPackage, Packages+1) }),
		manifest(func(m *Manifest) { m.Packages[0].Name = rep("n", ManifestFieldBytes+1) }),
		manifest(func(m *Manifest) { m.Packages[0].Version = rep("v", ManifestFieldBytes+1) }),
		manifest(func(m *Manifest) { m.Packages[0].Architecture = rep("a", ArchitectureBytes+1) }),
		manifest(func(m *Manifest) { m.RuntimeVersions = make([]ManifestEntry, RuntimeVersions+1) }),
		manifest(func(m *Manifest) { m.SetuidFiles = make([]SetuidFile, SetuidFiles+1) }),
		manifest(func(m *Manifest) { m.SetuidFiles[0].Path = "/" + rep("p", SetuidPathBytes) }),
		ConfigureBuild{BuildID: "b", CACertificate: rep("c", CACertificateBytes+1)},
		ConfigureBuild{BuildID: "b", Environment: map[string]string{rep("N", EnvironmentNameBytes+1): "v"}},
		ConfigureBuild{BuildID: "b", Environment: map[string]string{"N": rep("v", EnvironmentValueBytes+1)}},
	}
	for i, m := range refused {
		if _, err := Marshal(m); !isMessageError(err) {
			t.Errorf("case %d (%s) was taken: %v", i, m.Type(), err)
		}
	}
	accepted := []Message{
		manifest(func(m *Manifest) { m.Packages[0].Architecture = rep("a", ArchitectureBytes) }),
		manifest(func(m *Manifest) { m.SetuidFiles[0].Path = "/" + rep("p", SetuidPathBytes-1) }),
		ConfigureBuild{BuildID: "b", CACertificate: rep("c", CACertificateBytes),
			Environment: map[string]string{rep("N", EnvironmentNameBytes): rep("v", EnvironmentValueBytes)}},
	}
	for i, m := range accepted {
		if _, err := MarshalFrame(m); err != nil {
			t.Errorf("case %d (%s): %v", i, m.Type(), err)
		}
	}
}

// Image sessions (premium plan E, section 1.11).

func validSession() ConfigureSession {
	return ConfigureSession{MountPath: "/Users/someone/project", IdleSeconds: 7200}
}

func TestConfigureSessionRoundTrip(t *testing.T) {
	m := validSession()
	m.CACertificate = "-----BEGIN CERTIFICATE-----\nx\n-----END CERTIFICATE-----\n"
	b, err := Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	want := `{"caCertificate":"-----BEGIN CERTIFICATE-----\nx\n-----END CERTIFICATE-----\n","idleSeconds":7200,` +
		`"mountPath":"/Users/someone/project","type":"configureSession"}`
	if string(b) != want {
		t.Fatalf("got %s", b)
	}
	got, err := DecodeHostControl(b)
	if err != nil || !reflect.DeepEqual(got, m) {
		t.Fatalf("got %#v, %v", got, err)
	}
}

// Negative: a mount path that would cover the system, the share, the guest's
// state or root's home, or that is not a clean absolute path, is refused on
// decode and on encode.
func TestConfigureSessionRefusesMountPaths(t *testing.T) {
	for _, p := range []string{
		"", "/", "relative", "/a/../b", "/a/./b", "/a//b", "/a/", "/etc", "/etc/x", "/usr/local/p",
		"/mnt/share", "/mnt/share/workspace", "/mnt", "/var/lib/aviary/x", "/var/lib", "/root", "/root/p",
		"/proc/1", "/a\x00b", "/a\nb",
	} {
		m := validSession()
		m.MountPath = p
		if _, err := Marshal(m); err == nil {
			t.Errorf("%q: encoded", p)
		}
		b, _ := encodeCanonical(objectValue(map[string]value{
			"type": stringValue("configureSession"), "mountPath": stringValue(p),
			"caCertificate": stringValue(""), "idleSeconds": intValue(7200),
		}))
		if _, err := DecodeHostControl(b); err == nil || !isMessageError(err) {
			t.Errorf("%q: decoded, %v", p, err)
		}
	}
}

func TestConfigureSessionIdleRangeAndFields(t *testing.T) {
	for _, v := range []int64{SessionIdleSecondsMin - 1, SessionIdleSecondsMax + 1, 0, -1} {
		m := validSession()
		m.IdleSeconds = v
		if err := m.Validate(); err == nil {
			t.Errorf("idleSeconds %d accepted", v)
		}
	}
	for _, v := range []int64{SessionIdleSecondsMin, SessionIdleSecondsMax} {
		m := validSession()
		m.IdleSeconds = v
		if err := m.Validate(); err != nil {
			t.Errorf("idleSeconds %d: %v", v, err)
		}
	}
	for _, text := range []string{
		`{"type":"configureSession","mountPath":"/p","caCertificate":""}`,
		`{"type":"configureSession","mountPath":"/p","caCertificate":"","idleSeconds":7200,"argv":[]}`,
		`{"type":"configureSession","mountPath":"/p","caCertificate":"","idleSeconds":"7200"}`,
	} {
		if _, err := DecodeHostControl([]byte(text)); err == nil {
			t.Errorf("decoded %s", text)
		}
	}
	// It is a host message only.
	if _, err := DecodeGuestControl([]byte(`{"type":"configureSession","mountPath":"/p","caCertificate":"","idleSeconds":7200}`)); err == nil {
		t.Error("decoded from the guest")
	}
}

func TestSessionCleanedRoundTripAndCaps(t *testing.T) {
	m := SessionCleaned{FoundFiles: []string{"/home/agent/.npmrc", "/root/.ssh/id_ed25519"}, PrivilegeFault: ""}
	b, err := Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	if string(b) != `{"foundFiles":["/home/agent/.npmrc","/root/.ssh/id_ed25519"],"privilegeFault":"","type":"sessionCleaned"}` {
		t.Fatalf("got %s", b)
	}
	got, err := DecodeGuestControl(b)
	if err != nil || !reflect.DeepEqual(got, m) {
		t.Fatalf("got %#v, %v", got, err)
	}
	if _, err := DecodeHostControl(b); err == nil {
		t.Fatal("decoded from the host")
	}

	files := func(n, size int) []string {
		out := make([]string, n)
		for i := range out {
			p := "/" + strconv.Itoa(i) + "/"
			out[i] = p + strings.Repeat("a", size-len(p))
		}
		return out
	}
	// Boundaries: 64 paths and 512 bytes pass; 65 paths or 513 bytes are
	// refused on encode and on decode.
	ok := SessionCleaned{FoundFiles: files(SessionFoundFiles, SessionFoundFileBytes)}
	if err := ok.Validate(); err != nil {
		t.Fatalf("64 paths of 512 bytes: %v", err)
	}
	for name, bad := range map[string]SessionCleaned{
		"65 paths":      {FoundFiles: files(SessionFoundFiles+1, 10)},
		"513 bytes":     {FoundFiles: files(1, SessionFoundFileBytes+1)},
		"relative":      {FoundFiles: []string{"home/agent/.npmrc"}},
		"empty path":    {FoundFiles: []string{""}},
		"fault 513":     {PrivilegeFault: strings.Repeat("x", PrivilegeFaultBytes+1)},
		"fault newline": {PrivilegeFault: "a\nb"},
	} {
		if _, err := Marshal(bad); err == nil {
			t.Errorf("%s: encoded", name)
		}
		b, _ := encodeCanonical(objectValue(map[string]value{
			"type": stringValue("sessionCleaned"), "foundFiles": stringsValue(bad.FoundFiles),
			"privilegeFault": stringValue(bad.PrivilegeFault),
		}))
		if _, err := DecodeGuestControl(b); err == nil {
			t.Errorf("%s: decoded", name)
		}
	}
	if _, err := DecodeGuestControl([]byte(`{"type":"sessionCleaned","foundFiles":[]}`)); err == nil {
		t.Error("decoded without privilegeFault")
	}
}
