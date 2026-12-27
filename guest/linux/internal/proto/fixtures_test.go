package proto

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"
)

// The fixtures of tests/fixtures/vsock/ are the contract with the Swift side. cases.json lists every case; <file>.hex is the framed
// bytes as lowercase hex on one line; <file>.json is the payload, byte for
// byte; limits.json holds the limits.

var fixtureDir = filepath.Join("..", "..", "..", "..", "tests", "fixtures", "vsock")

type fixtureCase struct {
	Name      string `json:"name"`
	File      string `json:"file"`
	Channel   string `json:"channel"`
	Direction string `json:"direction"`
	Expect    string `json:"expect"`
	Reason    string `json:"reason"`
}

func loadCases(tb testing.TB) []fixtureCase {
	tb.Helper()
	data, err := os.ReadFile(filepath.Join(fixtureDir, "cases.json"))
	if err != nil {
		tb.Fatal(err)
	}
	var index struct {
		Cases []fixtureCase `json:"cases"`
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&index); err != nil {
		tb.Fatal(err)
	}
	return index.Cases
}

func fixtureHex(tb testing.TB, file string) []byte {
	tb.Helper()
	text, err := os.ReadFile(filepath.Join(fixtureDir, file+".hex"))
	if err != nil {
		tb.Fatal(err)
	}
	digits, ok := bytes.CutSuffix(text, []byte("\n"))
	if !ok || bytes.ContainsAny(digits, "ABCDEF\n\r \t") {
		tb.Fatalf("%s.hex is not lowercase hex on one line", file)
	}
	b, err := hex.DecodeString(string(digits))
	if err != nil {
		tb.Fatalf("%s.hex: %v", file, err)
	}
	return b
}

func fixtureJSON(tb testing.TB, file string) []byte {
	tb.Helper()
	b, err := os.ReadFile(filepath.Join(fixtureDir, file+".json"))
	if err != nil {
		tb.Fatal(err)
	}
	return b
}

// decodeCase decodes one payload with the decoder of the case's channel and
// direction.
func decodeCase(c fixtureCase, f Frame) (Message, error) {
	switch c.Channel + " " + c.Direction {
	case "control guestToHost":
		return DecodeGuestControlFrame(f)
	case "control hostToGuest":
		return DecodeHostControlFrame(f)
	case "events guestToHost":
		return DecodeGuestEventFrame(f)
	case "events hostToGuest":
		return DecodeAckFrame(f)
	}
	return nil, errors.New("unknown channel " + c.Channel + " " + c.Direction)
}

const fixtureULID = "01JD6Z8K2Q3W4E5R6T7Y8V9X0P"
const fixtureTime int64 = 1_763_625_684_000_000

var fixtureHello = Hello{
	ProtocolNumber: 1, GuestVersion: "0.1.0+0123456789ab", OS: "Ubuntu 24.04.3 LTS",
	BootTime: 1_763_625_600_000_000, ImageID: "img_" + fixtureULID,
	GuestInstanceID: "9f86d081884c7d659a2feaa0c55ad015", NextAnswer: 1,
}

var fixturePackages = []ManifestPackage{
	{Name: "bash", Version: "5.2.21-2ubuntu4", Architecture: "arm64"},
	{Name: "nodejs", Version: "22.11.0", Architecture: "arm64"},
	{Name: "tzdata", Version: "2024a-3ubuntu1.1", Architecture: "all"},
}

// expectedValues are the values of the Swift test's GuestFixtures.expected.
func expectedValues() map[string]Message {
	noImage := fixtureHello
	noImage.ImageID = ""
	out := map[string]Message{
		"hello":              fixtureHello,
		"hello-no-image":     noImage,
		"ready":              Ready{},
		"status":             Status{State: "idle"},
		"heartbeat":          Heartbeat{Sequence: 42, Time: fixtureTime},
		"heartbeat-max":      Heartbeat{Sequence: MaxSafeInteger, Time: fixtureTime},
		"step-result":        StepResult{Index: 0, ExitCode: 0, DurationMs: 15234, LastEventSequence: 17},
		"step-result-failed": StepResult{Index: 2, ExitCode: 1, DurationMs: 812, LastEventSequence: 40},
		"step-result-killed": StepResult{
			Index: 3, ExitCode: -1, DurationMs: 1_800_000, LastEventSequence: MaxSafeInteger,
		},
		"step-result-no-output": StepResult{Index: 4, ExitCode: 0, DurationMs: 15234},
		"manifest": Manifest{
			Packages:        fixturePackages,
			RuntimeVersions: []ManifestEntry{{Name: "node", Version: "22.11.0"}},
			SetuidFiles: []SetuidFile{
				{Path: "/usr/bin/chage", Mode: "2755"},
				{Path: "/usr/bin/passwd", Mode: "4755"},
				{Path: "/usr/bin/su", Mode: "4755"},
			},
		},
		"manifest-empty": Manifest{
			Packages: []ManifestPackage{}, RuntimeVersions: []ManifestEntry{}, SetuidFiles: []SetuidFile{},
		},
		"manifest-setuid-and-setgid": Manifest{
			Packages:        fixturePackages,
			RuntimeVersions: []ManifestEntry{{Name: "node", Version: "22.11.0"}},
			SetuidFiles:     []SetuidFile{{Path: "/usr/lib/demo", Mode: "6750"}},
		},
		"configure-build": ConfigureBuild{
			BuildID: "build_" + fixtureULID, CACertificate: "",
			Environment: map[string]string{"DEBIAN_FRONTEND": "noninteractive", "LANG": "C.UTF-8"},
		},
		"configure-build-ca": ConfigureBuild{
			BuildID: "build_" + fixtureULID,
			CACertificate: "-----BEGIN CERTIFICATE-----\nMIIBszCCAVmgAwIBAgIUQ0E=\n" +
				"-----END CERTIFICATE-----\n",
			Environment: map[string]string{},
		},
		"provision-step": ProvisionStep{
			Index: 0, Name: "image.packages.apt",
			Script:    "apt-get install -y --no-install-recommends jq ripgrep\n",
			TimeoutMs: 1_800_000,
		},
		"provision-step-escapes": ProvisionStep{
			Index: 1, Name: "image.steps[0] caf\u00e9",
			Script:    "printf '%s\\n' \"caf\u00e9 \U0001F426\" /tmp\t\u0001\u007f\r\nexit 0\n",
			TimeoutMs: 60000,
		},
		"collect-manifest": CollectManifest{},
		"clean-image":      CleanImage{ProjectPath: "/Users/dev/Code/demo"},
		"clean-image-base": CleanImage{ProjectPath: ""},
		"poweroff":         Poweroff{},
		"step-output": StepOutput{
			Sequence: 1, Index: 0, Stream: StreamStdout,
			Data: []byte("Reading package lists...\n"),
		},
		"step-output-stderr": StepOutput{
			Sequence: 2, Index: 0, Stream: StreamStderr,
			Data: []byte{0x00, 0xFF, 0x1B, 0x5B, 0x33, 0x31, 0x6D, 0x0A},
		},
		"ack":      Ack{Sequence: 64},
		"ack-zero": Ack{Sequence: 0},
	}
	maps.Copy(out, runExpectedValues())
	maps.Copy(out, contextExpectedValues())
	maps.Copy(out, directExpectedValues())
	out["sift-report"] = SiftReport{Rule: "go-test", Calls: 3, BytesIn: 3000, BytesOut: 120, LinesLeftOut: 85}
	out["ssh-agent-request"] = SSHAgentRequest{ID: 7, Message: []byte{11}}
	out["ssh-agent-reply"] = SSHAgentReply{ID: 7, Message: []byte{12, 0, 0, 0, 0}}
	out["ssh-agent-reply-failure"] = SSHAgentReply{ID: 7}
	sshRun, ok := out["configure-run"].(ConfigureRun)
	if !ok {
		panic("no configure-run expected value")
	}
	sshRun.SSHAgent = true
	out["configure-run-ssh-agent"] = sshRun
	form, err := os.ReadFile("../../../../tests/fixtures/agent-form/codex.json")
	if err != nil {
		panic(err)
	}
	formRun := sshRun
	formRun.SSHAgent = false
	formRun.AgentForm = form
	out["configure-run-agent-form"] = formRun
	formRun.AgentForm = bytes.Repeat([]byte(" "), AgentFormBytes)
	out["configure-run-agent-form-4096-bytes"] = formRun
	return out
}

func TestFixturesAreFound(t *testing.T) {
	cases := loadCases(t)
	if len(cases) != 561 {
		t.Errorf("cases.json has %d cases, want 561", len(cases))
	}
	counts := map[string]int{}
	names := map[string]bool{}
	for _, c := range cases {
		counts[c.Expect]++
		if names[c.Name] {
			t.Errorf("case %s appears twice", c.Name)
		}
		names[c.Name] = true
	}
	if counts["value"] == 0 || counts["refuseFrame"] == 0 || counts["refuseMessage"] == 0 {
		t.Errorf("cases by expectation: %v", counts)
	}
	if len(counts) != 3 {
		t.Errorf("unknown expectations: %v", counts)
	}
}

func TestEveryFixtureFileIsUsedAndEveryCaseHasItsFiles(t *testing.T) {
	cases := loadCases(t)
	entries, err := os.ReadDir(fixtureDir)
	if err != nil {
		t.Fatal(err)
	}
	files := map[string]bool{}
	stems := map[string]bool{}
	for _, e := range entries {
		name := e.Name()
		files[name] = true
		if name == "cases.json" || name == "limits.json" {
			continue
		}
		if ext := filepath.Ext(name); ext == ".hex" || ext == ".json" {
			stems[strings.TrimSuffix(name, ext)] = true
		}
	}
	used := map[string]bool{}
	for _, c := range cases {
		used[c.File] = true
		if !files[c.File+".hex"] {
			t.Errorf("%s: no %s.hex", c.Name, c.File)
		}
		// Terminal frames are binary: they have a hex file and no JSON file.
		if files[c.File+".json"] != (c.Expect != "refuseFrame" && c.Channel != "terminal") {
			t.Errorf("%s: %s.json present is %v", c.Name, c.File, files[c.File+".json"])
		}
	}
	if !reflect.DeepEqual(stems, used) {
		t.Errorf("fixture files %v, used %v", sortedKeys(stems), sortedKeys(used))
	}
}

func sortedKeys(m map[string]bool) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func TestEveryValueCaseHasAnExpectedValue(t *testing.T) {
	expected := expectedValues()
	valueCases := map[string]bool{}
	for _, c := range loadCases(t) {
		if c.Expect == "value" {
			valueCases[c.Name] = true
		}
	}
	names := map[string]bool{}
	for name := range expected {
		names[name] = true
	}
	for name := range terminalExpectedValues() {
		names[name] = true
	}
	if !reflect.DeepEqual(valueCases, names) {
		t.Errorf("value cases %v, expected values %v", sortedKeys(valueCases), sortedKeys(names))
	}
}

// TestFixtures runs every case: the same value or the same refusal as Swift.
func TestFixtures(t *testing.T) {
	expected := expectedValues()
	for _, c := range loadCases(t) {
		t.Run(c.Name, func(t *testing.T) {
			b := fixtureHex(t, c.File)
			if c.Channel == "terminal" {
				checkTerminalCase(t, c, b)
				return
			}
			switch c.Expect {
			case "refuseFrame":
				_, err := DecodeAll(b)
				var fe *FrameError
				if !errors.As(err, &fe) {
					t.Fatalf("want a FrameError, got %v", err)
				}
				// Delivered one byte at a time, the bytes are refused too.
				if err := decodeByteByByte(b); !errors.As(err, &fe) {
					t.Fatalf("byte by byte: want a FrameError, got %v", err)
				}
				// The stream reader agrees.
				if _, err := readAllFrames(b); !errors.As(err, &fe) {
					t.Fatalf("reader: want a FrameError, got %v", err)
				}
			case "refuseMessage":
				f := oneFrame(t, b, fixtureJSON(t, c.File))
				m, err := decodeCase(c, f)
				var me *MessageError
				if !errors.As(err, &me) {
					t.Fatalf("want a MessageError, got %#v, %v", m, err)
				}
			case "value":
				payload := fixtureJSON(t, c.File)
				f := oneFrame(t, b, payload)
				m, err := decodeCase(c, f)
				if err != nil {
					t.Fatalf("decode: %v", err)
				}
				want, ok := expected[c.Name]
				if !ok {
					t.Fatalf("no expected value")
				}
				if !reflect.DeepEqual(m, want) {
					t.Errorf("decoded %#v\nwant    %#v", m, want)
				}
				got, err := Marshal(want)
				if err != nil {
					t.Fatalf("encode: %v", err)
				}
				if !bytes.Equal(got, payload) {
					t.Errorf("encodes to\n%s\nwant\n%s", got, payload)
				}
				framed, err := MarshalFrame(want)
				if err != nil {
					t.Fatalf("frame: %v", err)
				}
				if !bytes.Equal(framed, b) {
					t.Errorf("frames to %x, want %x", framed, b)
				}
			default:
				t.Fatalf("unknown expectation %q", c.Expect)
			}
		})
	}
}

// oneFrame checks that b is exactly one frame of type JSON carrying payload.
func oneFrame(t *testing.T, b, payload []byte) Frame {
	t.Helper()
	frames, err := DecodeAll(b)
	if err != nil {
		t.Fatalf("frames: %v", err)
	}
	if len(frames) != 1 {
		t.Fatalf("%d frames, want 1", len(frames))
	}
	if frames[0].Type != FrameTypeJSON || !bytes.Equal(frames[0].Payload, payload) {
		t.Fatalf("frame %x does not carry the .json bytes", frames[0].Payload)
	}
	return frames[0]
}

func decodeByteByByte(b []byte) error {
	d := NewDecoder()
	for i := range b {
		input := b[i : i+1]
		for len(input) > 0 {
			f, rest, err := d.Next(input)
			if err != nil {
				return err
			}
			if f == nil {
				break
			}
			input = rest
		}
	}
	return d.Finish()
}

func readAllFrames(b []byte) ([]Frame, error) {
	r := NewReader(bytes.NewReader(b))
	var frames []Frame
	for {
		f, err := r.ReadFrame()
		if errors.Is(err, io.EOF) {
			return frames, nil
		}
		if err != nil {
			return nil, err
		}
		frames = append(frames, f)
	}
}

func TestLimitsMatchTheSharedFixture(t *testing.T) {
	data, err := os.ReadFile(filepath.Join(fixtureDir, "limits.json"))
	if err != nil {
		t.Fatal(err)
	}
	var limits map[string]int64
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	var raw map[string]json.Number
	if err := dec.Decode(&raw); err != nil {
		t.Fatal(err)
	}
	limits = map[string]int64{}
	for k, v := range raw {
		n, err := v.Int64()
		if err != nil {
			t.Fatalf("%s: %v", k, err)
		}
		limits[k] = n
	}
	goSide := map[string]int64{
		"frameMaxPayload":       MaxPayload,
		"frameHeader":           HeaderLength,
		"messageRoom":           MessageRoom,
		"messageFrameType":      int64(FrameTypeJSON),
		"maxSafeInteger":        MaxSafeInteger,
		"jsonDepth":             JSONDepth,
		"jsonValues":            JSONValues,
		"protocolNumberMin":     ProtocolNumberMin,
		"protocolNumberMax":     ProtocolNumberMax,
		"protocolCurrent":       ProtocolNumber,
		"sshAgentMessageBytes":  SSHAgentBytes,
		"identifierBytes":       IdentifierBytes,
		"versionBytes":          VersionBytes,
		"osBytes":               OSBytes,
		"stateBytes":            StateBytes,
		"stepIndexMax":          StepIndexMax,
		"stepNameBytes":         StepNameBytes,
		"scriptBytes":           ScriptBytes,
		"timeoutMsMin":          TimeoutMsMin,
		"timeoutMsMax":          TimeoutMsMax,
		"exitCodeMin":           ExitCodeMin,
		"exitCodeMax":           ExitCodeMax,
		"caCertificateBytes":    CACertificateBytes,
		"environmentEntries":    EnvironmentEntries,
		"environmentNameBytes":  EnvironmentNameBytes,
		"environmentValueBytes": EnvironmentValueBytes,
		"pathBytes":             PathBytes,
		"packages":              Packages,
		"runtimeVersions":       RuntimeVersions,
		"manifestFieldBytes":    ManifestFieldBytes,
		"architectureBytes":     ArchitectureBytes,
		"setuidFiles":           SetuidFiles,
		"setuidPathBytes":       SetuidPathBytes,
		"setuidModeDigits":      SetuidModeDigits,
		"stepOutputBytes":       StepOutputBytes,
		"userNameBytes":         UserNameBytes,
		"userIdMin":             UserIDMin,
		"userIdMax":             UserIDMax,
		"argvEntries":           ArgvEntries,
		"argumentBytes":         ArgumentBytes,
		"vmLocalFolders":        VMLocalFolders,
		"protectedPaths":        MaxProtectedPaths,
		"protectedPathBytes":    ProtectedPathBytes,
		"sessionFoundFiles":     SessionFoundFiles,
		"sessionFoundFileBytes": SessionFoundFileBytes,
		"privilegeFaultBytes":   PrivilegeFaultBytes,
		"sessionIdleSecondsMin": SessionIdleSecondsMin,
		"sessionIdleSecondsMax": SessionIdleSecondsMax,
		"relativePathBytes":     RelativePathBytes,
		"homeFiles":             HomeFiles,
		"homeFilesBytes":        HomeFilesBytes,
		"homeFileModeDigits":    HomeFileModeDigits,
		"termBytes":             TermBytes,
		"terminalDimensionMin":  TerminalDimensionMin,
		"terminalDimensionMax":  TerminalDimensionMax,
		"agentExitCodeMax":      AgentExitCodeMax,
		"agentSignalMax":        AgentSignalMax,
		"terminalPayloadBytes":  TerminalPayloadBytes,
		"frozenMax":             FrozenMax,
		"portControl":           int64(PortControl),
		"portTerminal":          int64(PortTerminal),
		"portEvents":            int64(PortEvents),
		"portBulk":              int64(PortBulk),
		"portShell":             int64(PortShell),
		"portForward":           int64(PortForward),
		"forwardPorts":          MaxForwardPorts,
		"forwardOpenPayload":    ForwardOpenPayload,
		"systemFiles":           SystemFiles,
		"systemFilesBytes":      SystemFilesBytes,
		"agentFormBytes":        AgentFormBytes,
		"systemFilePathBytes":   SystemFilePathBytes,
		"contextFiles":          ContextFiles,
		"contextIdBytes":        ContextIDBytes,
		"contextListFiles":      ContextListFiles,
		"contextIndexMax":       ContextIndexMax,
		"contextDataBytes":      ContextDataBytes,
	}
	if !reflect.DeepEqual(limits, goSide) {
		t.Errorf("limits.json %v\nGo side     %v", limits, goSide)
	}
	if StepIndexMin != 0 {
		t.Errorf("StepIndexMin is %d", StepIndexMin)
	}
}
