package proto

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// The shared bytes of the forward channel; the Swift tests read the same file.
type forwardFixture struct {
	Open []struct {
		Port uint32 `json:"port"`
		Hex  string `json:"hex"`
	} `json:"open"`
	BadOpen []struct {
		Name string `json:"name"`
		Hex  string `json:"hex"`
	} `json:"badOpen"`
	Ready   string `json:"ready"`
	Refused []struct {
		Reason byte   `json:"reason"`
		Hex    string `json:"hex"`
	} `json:"refused"`
	BadAnswer []struct {
		Name string `json:"name"`
		Hex  string `json:"hex"`
	} `json:"badAnswer"`
}

func loadForwardFixture(t *testing.T) forwardFixture {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(fixtureDir, "forward", "frames.json"))
	if err != nil {
		t.Fatal(err)
	}
	var f forwardFixture
	if err := json.Unmarshal(b, &f); err != nil {
		t.Fatal(err)
	}
	if len(f.Open) == 0 || len(f.BadOpen) == 0 || len(f.Refused) == 0 || len(f.BadAnswer) == 0 {
		t.Fatal("the fixture is incomplete")
	}
	return f
}

func unhex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestForwardFramesMatchTheFixture(t *testing.T) {
	f := loadForwardFixture(t)
	for _, c := range f.Open {
		want := unhex(t, c.Hex)
		if got := EncodeForwardOpen(c.Port); !bytes.Equal(got, want) {
			t.Errorf("open %d: %x, want %x", c.Port, got, want)
		}
		// The reader takes the frame and not one byte more.
		rest := []byte("relayed bytes")
		r := bytes.NewReader(append(append([]byte{}, want...), rest...))
		port, err := ReadForwardOpen(r)
		if err != nil || port != c.Port {
			t.Errorf("read open %d: %d, %v", c.Port, port, err)
		}
		if left, _ := io.ReadAll(r); !bytes.Equal(left, rest) {
			t.Errorf("open %d: the reader took relayed bytes, left %q", c.Port, left)
		}
	}
	if got := EncodeForwardReady(); !bytes.Equal(got, unhex(t, f.Ready)) {
		t.Errorf("ready %x", got)
	}
	if err := ReadForwardAnswer(bytes.NewReader(unhex(t, f.Ready))); err != nil {
		t.Errorf("read ready: %v", err)
	}
	for _, c := range f.Refused {
		want := unhex(t, c.Hex)
		if got := EncodeForwardRefused(ForwardRefusal(c.Reason)); !bytes.Equal(got, want) {
			t.Errorf("refused %d: %x, want %x", c.Reason, got, want)
		}
		var re *ForwardRefusedError
		if err := ReadForwardAnswer(bytes.NewReader(want)); !errors.As(err, &re) || byte(re.Reason) != c.Reason {
			t.Errorf("read refused %d: %v", c.Reason, err)
		}
	}
	for _, c := range f.BadAnswer {
		var fe *FrameError
		err := ReadForwardAnswer(bytes.NewReader(unhex(t, c.Hex)))
		if !errors.As(err, &fe) && !errors.Is(err, io.ErrUnexpectedEOF) {
			t.Errorf("bad answer %s: %v", c.Name, err)
		}
	}
}

// Every bad open frame is refused, and an oversized length is refused
// after the header: no payload is read or held.
func TestForwardOpenRefusals(t *testing.T) {
	f := loadForwardFixture(t)
	for _, c := range f.BadOpen {
		b := unhex(t, c.Hex)
		src := &readCounter{r: io.MultiReader(bytes.NewReader(b), strings.NewReader(strings.Repeat("x", 4096)))}
		_, err := ReadForwardOpen(src)
		var fe *FrameError
		if !errors.As(err, &fe) {
			t.Errorf("%s: %v", c.Name, err)
		}
		if src.n > HeaderLength+ForwardOpenPayload {
			t.Errorf("%s: read %d bytes", c.Name, src.n)
		}
	}
	for _, short := range []string{"", "00000004", "0000000401", "00000004010000"} {
		_, err := ReadForwardOpen(bytes.NewReader(unhex(t, short)))
		if !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF) {
			t.Errorf("short %q: %v", short, err)
		}
	}
}

func forwardRun(ports ...int64) ConfigureRun {
	return runWith(func(m *ConfigureRun) { m.ForwardPorts = ports })
}

func TestForwardPortsRoundTrip(t *testing.T) {
	m := forwardRun(8080, 3000)
	payload, err := Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(payload), `"forwardPorts":[8080,3000]`) {
		t.Errorf("payload %s", payload)
	}
	back, err := DecodeHostControl(payload)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(back, m) {
		t.Errorf("round trip\n%#v\nwant\n%#v", back, m)
	}
}

// A run without forwarded ports sends no forwardPorts field, so a guest of
// protocol 4 still reads the message.
func TestNoForwardPortsSendsNoField(t *testing.T) {
	payload, err := Marshal(baseConfigureRun())
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(payload), "forwardPorts") {
		t.Errorf("payload has forwardPorts: %s", payload)
	}
}

func TestForwardPortsRefusals(t *testing.T) {
	seventeen := []int64{}
	for i := int64(1); i <= 17; i++ {
		seventeen = append(seventeen, 8000+i)
	}
	cases := map[string]ConfigureRun{
		"seventeen": forwardRun(seventeen...),
		"zero":      forwardRun(0),
		"negative":  forwardRun(-1),
		"65536":     forwardRun(65536),
		"twice":     forwardRun(8080, 8080),
	}
	for what, m := range cases {
		refusedMessage(t, m, what)
	}
	if err := forwardRun(seventeen[:16]...).Validate(); err != nil {
		t.Errorf("sixteen ports: %v", err)
	}
	if err := forwardRun(1, 65535).Validate(); err != nil {
		t.Errorf("the ends of the range: %v", err)
	}
	// On the wire: present but empty, not a number, not a list.
	payload, err := Marshal(forwardRun(8080))
	if err != nil {
		t.Fatal(err)
	}
	for what, change := range map[string]string{
		"empty":      `"forwardPorts":[]`,
		"string":     `"forwardPorts":["8080"]`,
		"not a list": `"forwardPorts":8080`,
	} {
		bad := strings.Replace(string(payload), `"forwardPorts":[8080]`, change, 1)
		if _, err := DecodeHostControl([]byte(bad)); err == nil {
			t.Errorf("%s: decoded", what)
		}
	}
	// The refusal names the field.
	if err := forwardRun(0).Validate(); err == nil || !strings.Contains(err.Error(), "forwardPorts") {
		t.Errorf("zero: %v", err)
	}
}
