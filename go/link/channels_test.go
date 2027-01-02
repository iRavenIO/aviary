package link

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"reflect"
	"strings"
	"testing"
)

func TestMessagesArriveAsSent(t *testing.T) {
	for _, m := range []Message{
		Hello{Contract: ContractVersion, Version: "1.2.3", Ended: true},
		Configure{MAC: "02:00:00:00:00:01", CertificateAuthority: "PEM", Probes: []string{"10.0.0.1:443", "[fd00::1]:6443"}},
		Configured{Reached: []string{"10.0.0.1:443"}, Error: "why"},
		Start{
			ID: MainExec, Argv: []string{"sh", "-c", "echo <&>\n"}, Dir: "/work", Env: []string{"A=b=c", "E="},
			Input: true, Terminal: &Size{Columns: 80, Rows: 24}, Form: `{"home":[]}`,
			Files: []RootFile{{Path: "/etc/agent/settings.json", Text: "{}"}},
		},
		Mode{Mode: "plan"},
		Started{ID: "x-1"}, NotStarted{ID: "x-1", Error: "no such file"},
		Signal{ID: "main", Signal: "SIGINT"}, Resize{ID: "main", Size: Size{1000, 1}},
		Exited{ID: "main", Status: 255}, Exited{ID: "main", Signal: 9}, Stop{GraceSeconds: 10}, Stopped{},
		Drops{Packets: 1<<64 - 1},
	} {
		var b bytes.Buffer
		if err := WriteMessage(&b, m); err != nil {
			t.Fatalf("%T: %v", m, err)
		}
		from, name := m.kind().sender()
		ch := ControlChannel
		if name == ReportsChannel.Name {
			ch = ReportsChannel
		}
		got, err := ReadMessage(&b, ch, from)
		if err != nil || !reflect.DeepEqual(got, m) {
			t.Errorf("got %+v, %v; want %+v", got, err, m)
		}
	}
}

func raw(k kind, body string) []byte {
	b := binary.BigEndian.AppendUint32(nil, uint32(len(body)+1))
	return append(append(b, byte(k)), body...)
}

func TestReadMessageRefuses(t *testing.T) {
	const start = `{"id":"main","argv":["a"],"dir":"/","env":[],"input":false,"terminal":null}`
	if _, err := ReadMessage(bytes.NewReader(raw(kindStart, start)), ControlChannel, KeeperSide); err != nil {
		t.Fatal("the message that the cases change is refused:", err)
	}
	change := func(old, now string) []byte { return raw(kindStart, strings.Replace(start, old, now, 1)) }
	for name, c := range map[string]struct {
		b    []byte
		ch   Channel
		from Side
	}{
		"a member more":              {b: change(`"id"`, `"more":1,"id"`)},
		"a member twice":             {b: change(`"id":"main"`, `"id":"main","id":"other"`)},
		"a name in other letters":    {b: change(`"id"`, `"ID"`)},
		"a name with a long s":       {b: raw(kindSignal, `{"id":"main","ſignal":"SIGINT"}`)},
		"not UTF-8":                  {b: change(`"a"`, "\"\xff\"")},
		"two values":                 {b: raw(kindStart, start+`{}`)},
		"an array":                   {b: raw(kindStart, `[`+start+`]`)},
		"null":                       {b: raw(kindStart, `null`)},
		"deep":                       {b: raw(kindStart, strings.Repeat(`{"a":`, 5000)+`1`+strings.Repeat(`}`, 5000))},
		"a bad id":                   {b: change(`"main"`, `"../main"`)},
		"no arguments":               {b: change(`["a"]`, `[]`)},
		"an argument with a zero":    {b: change(`["a"]`, `["a\u0000b"]`)},
		"a folder that is not whole": {b: change(`"/"`, `"work"`)},
		"a folder that climbs":       {b: change(`"/"`, `"/work/../etc"`)},
		"a variable twice":           {b: change(`"env":[]`, `"env":["A=1","A=2"]`)},
		"a variable without a name":  {b: change(`"env":[]`, `"env":["=1"]`)},
		"a terminal without input":   {b: change(`null`, `{"columns":80,"rows":24}`)},
		"files without a form":       {b: change(`"id"`, `"files":[{"path":"/etc/a/b","text":""}],"id"`)},
		"a file outside /etc":        {b: change(`"id"`, `"form":"{}","files":[{"path":"/usr/a","text":""}],"id"`)},
		"a file that climbs":         {b: change(`"id"`, `"form":"{}","files":[{"path":"/etc/../root/a","text":""}],"id"`)},
		"a file twice":               {b: change(`"id"`, `"form":"{}","files":[{"path":"/etc/a","text":""},{"path":"/etc/a","text":""}],"id"`)},
		"files that are too long":    {b: change(`"id"`, `"form":"{}","files":[{"path":"/etc/a","text":"`+strings.Repeat("a", MaxRootBytes+1)+`"}],"id"`)},
		"too many files":             {b: change(`"id"`, `"form":"{}","files":[`+strings.Repeat(`{"path":"/etc/a","text":""},`, MaxRootFiles)+`{"path":"/etc/b","text":""}],"id"`)},
		"an unknown mode":            {b: raw(kindMode, `{"mode":"anything"}`), ch: ReportsChannel, from: GuestSide},
		"a mode from the keeper":     {b: raw(kindMode, `{"mode":"plan"}`), ch: ReportsChannel},
		"an unknown signal":          {b: raw(kindSignal, `{"id":"main","signal":"SIGSTOP"}`)},
		"a group address":            {b: raw(kindConfigure, `{"mac":"03:00:00:00:00:01","certificate_authority":"","probes":[]}`)},
		"a probe by name":            {b: raw(kindConfigure, `{"mac":"02:00:00:00:00:01","certificate_authority":"","probes":["example.com:1"]}`)},
		"an unknown kind":            {b: raw(0x3f, `{}`)},
		"a kind of the other end":    {b: raw(kindStopped, `{}`)},
		"a start from the guest":     {b: raw(kindStart, start), from: GuestSide},
		"an exit on reports":         {b: raw(kindExited, `{"id":"main","status":0,"signal":0}`), ch: ReportsChannel, from: GuestSide},
		"drops on control":           {b: raw(kindDrops, `{"packets":1}`), from: GuestSide},
		"too long":                   {b: []byte{0, 0x10, 0, 1, byte(kindStart)}},
		"too long for a guest":       {b: []byte{0, 0, 0x40, 1, byte(kindHello)}, from: GuestSide},
		"empty":                      {b: []byte{0, 0, 0, 0}},
		"cut in the length":          {b: []byte{0, 0}},
		"cut in the kind":            {b: []byte{0, 0, 0, 9}},
		"cut in the body":            {b: raw(kindStart, start)[:20]},
	} {
		if c.ch.Name == "" {
			c.ch = ControlChannel
		}
		if c.from == 0 {
			c.from = KeeperSide
		}
		m, err := ReadMessage(bytes.NewReader(c.b), c.ch, c.from)
		if !errors.Is(err, ErrChannel) || m != nil {
			t.Errorf("%s: %+v, %v", name, m, err)
		}
	}
	if _, err := ReadMessage(bytes.NewReader(nil), ControlChannel, KeeperSide); err != io.EOF {
		t.Errorf("the end between messages: %v", err)
	}
}

func TestRefusalTellsNoSecret(t *testing.T) {
	for _, env := range []string{`"env":["hidden"]`, `"env":["hidden=1","hidden=1"]`, `"env":[],"hidden":1`} {
		_, err := ReadMessage(bytes.NewReader(raw(kindStart, `{"id":"main","argv":["a"],"dir":"/",`+env+`}`)), ControlChannel, KeeperSide)
		if err == nil || strings.Contains(err.Error(), "hidden") {
			t.Errorf("%s: %v", env, err)
		}
	}
}

func TestPackets(t *testing.T) {
	buf := make([]byte, MaxPacket)
	for _, n := range []int{MinPacket, MaxPacket} {
		var b bytes.Buffer
		if err := WritePacket(&b, pattern(n)); err != nil {
			t.Fatal(err)
		}
		if got, err := ReadPacket(&b, buf); err != nil || !bytes.Equal(got, pattern(n)) {
			t.Errorf("%d bytes: %v", n, err)
		}
	}
	for _, n := range []int{0, MinPacket - 1, MaxPacket + 1, 65535} {
		if err := WritePacket(io.Discard, make([]byte, n)); err == nil {
			t.Errorf("sent %d bytes", n)
		}
		b := append(binary.BigEndian.AppendUint16(nil, uint16(n)), make([]byte, n)...)
		if _, err := ReadPacket(bytes.NewReader(b), buf); !errors.Is(err, ErrChannel) {
			t.Errorf("took %d bytes: %v", n, err)
		}
	}
	if _, err := ReadPacket(bytes.NewReader([]byte{0, 20, 1}), buf); !errors.Is(err, ErrChannel) {
		t.Errorf("a packet that is cut off: %v", err)
	}
	if _, err := ReadPacket(bytes.NewReader(nil), buf); err != io.EOF {
		t.Errorf("the end between packets: %v", err)
	}
}

func TestChannels(t *testing.T) {
	e := connect(t, nil, nil)
	ctx := within(t)
	ends := map[Side][2]*Link{KeeperSide: {e.keeper, e.guest}, GuestSide: {e.guest, e.keeper}}
	for _, ch := range channels {
		from, to := ends[ch.Opener][0], ends[ch.Opener][1]
		id := ""
		if ch.Many {
			id = "x-1"
		}
		near, err := from.OpenChannel(ctx, ch, id)
		if err != nil {
			t.Fatal(ch.Name, err)
		}
		far, err := to.Accept(ctx, ch.Lane)
		if err != nil {
			t.Fatal(ch.Name, err)
		}
		for _, s := range []*Stream{near, far} {
			if got, gotID, err := s.Channel(); got != ch || gotID != id || err != nil {
				t.Errorf("%s: %+v %q %v", ch.Name, got, gotID, err)
			}
		}
		if _, err := to.OpenChannel(ctx, ch, id); err == nil {
			t.Errorf("%s: the wrong end opened it", ch.Name)
		}
		near.Reset(0)
	}
	for _, c := range []struct {
		from  *Link
		lane  Lane
		class Class
		label string
	}{
		{e.guest, Main, Control, "control"},
		{e.keeper, Main, Bulk, "control"},
		{e.keeper, Main, Control, "control/main"},
		{e.guest, Main, Interactive, "output"},
		{e.guest, Main, Interactive, "output/"},
		{e.guest, Main, Interactive, "output/A"},
		{e.guest, Main, Interactive, "output/a/b"},
		{e.guest, Main, Interactive, "tunnel"},
		{e.guest, Frames, Interactive, "output/main"},
		{e.guest, Main, Interactive, "shell"},
		{e.guest, Main, Interactive, ""},
	} {
		to := e.keeper
		if c.from == e.keeper {
			to = e.guest
		}
		near, far := stream(t, c.from, to, c.lane, c.class, c.label)
		if ch, _, err := far.Channel(); !errors.Is(err, ErrChannel) {
			t.Errorf("%q passes as %+v: %v", c.label, ch, err)
		}
		near.Reset(0)
	}
}

func TestRefuseTellsThePeer(t *testing.T) {
	e := connect(t, nil, nil)
	stream(t, e.keeper, e.guest, Main, Control, "control")
	_ = e.guest.Refuse()
	var end *EndedError
	if err := ended(t, e.keeper); !errors.As(err, &end) || end.Code != EndFault {
		t.Errorf("the keeper got %v", err)
	}
	if !errors.Is(e.guest.Err(), ErrChannel) {
		t.Errorf("the guest says %v", e.guest.Err())
	}
}

func FuzzMessage(f *testing.F) {
	f.Add(raw(kindStart, `{"id":"main","argv":["a"],"dir":"/","env":["A=b"],"input":true,"terminal":{"columns":1,"rows":1}}`))
	f.Add(raw(kindConfigure, `{"mac":"02:00:00:00:00:01","certificate_authority":"","probes":["1.1.1.1:1"]}`))
	f.Add(raw(kindExited, `{"id":"main","status":0,"signal":0}`))
	f.Fuzz(func(t *testing.T, b []byte) {
		for _, from := range []Side{KeeperSide, GuestSide} {
			m, err := ReadMessage(bytes.NewReader(b), ControlChannel, from)
			if err != nil {
				continue
			}
			var again bytes.Buffer
			if err := WriteMessage(&again, m); err != nil {
				t.Fatalf("read but not written: %v", err)
			}
			if back, err := ReadMessage(&again, ControlChannel, from); err != nil || !reflect.DeepEqual(back, m) {
				t.Fatalf("%+v came back as %+v, %v", m, back, err)
			}
		}
	})
}
