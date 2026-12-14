package proto

import (
	"fmt"
	"reflect"
	"strings"
	"testing"
)

const containerID = "0123456789abcdef"

// goldenContainers is the same text as GuestContainerMessageTests.golden in
// shared/AviaryKit/Tests/AviaryKitTests/GuestFrameTests.swift.
const goldenContainers = `{"containers":[{"exitCode":0,"id":"0123456789abcdef","image":"nginx",` +
	`"name":"web","ports":"8080->80/tcp","project":"app","startedAt":1700000000,"state":"running"}],"type":"containers"}`

func containerRow(id string) ContainerRow {
	return ContainerRow{ID: id, Name: "web", Image: "docker.io/library/nginx:latest",
		Ports: "127.0.0.1:8080->80/tcp", Project: "app", State: "running", StartedAt: 1_700_000_000}
}

func TestContainerFramesRoundTrip(t *testing.T) {
	for _, m := range []Message{
		Containers{Rows: []ContainerRow{containerRow(containerID), {ID: strings.Repeat("f", 64), State: "exited", ExitCode: -1}}},
		Containers{Rows: []ContainerRow{}},
		ContainerLog{ID: containerID, Sequence: 3, Data: []byte("\x00\x1b[31mred\xff\n")},
	} {
		out, err := Marshal(m)
		if err != nil {
			t.Fatal(err)
		}
		back, err := DecodeGuestControl(out)
		if err != nil || !reflect.DeepEqual(back, m) {
			t.Fatalf("decoded %#v, %v", back, err)
		}
	}
	for _, m := range []Message{
		ContainerWatch{On: true}, ContainerLogWatch{ID: containerID, On: true},
		ContainerAction{ID: containerID, Action: "restart"},
	} {
		out, err := Marshal(m)
		if err != nil {
			t.Fatal(err)
		}
		back, err := DecodeHostControl(out)
		if err != nil || !reflect.DeepEqual(back, m) {
			t.Fatalf("decoded %#v, %v", back, err)
		}
	}
	out, _ := Marshal(ContainerAction{ID: containerID, Action: "stop"})
	if string(out) != `{"action":"stop","id":"`+containerID+`","type":"containerAction"}` {
		t.Fatalf("encoded %s", out)
	}
	golden := Containers{Rows: []ContainerRow{{ID: containerID, Name: "web", Image: "nginx",
		Ports: "8080->80/tcp", Project: "app", State: "running", StartedAt: 1_700_000_000}}}
	if out, err := Marshal(golden); err != nil || string(out) != goldenContainers {
		t.Fatalf("encoded %s, %v", out, err)
	}
	if ProtocolNumber != 10 {
		t.Fatalf("protocol %d", ProtocolNumber)
	}
}

// TestContainerFramesRefused holds the negative tests of task K4: an
// over-long list, a bad state word, an id with '/', a log chunk over the
// limit, and texts or numbers out of bounds.
func TestContainerFramesRefused(t *testing.T) {
	row := func(r ContainerRow) string {
		out, err := Marshal(Containers{Rows: []ContainerRow{containerRow(containerID)}})
		if err != nil {
			t.Fatal(err)
		}
		good := string(out)
		_ = r
		return good
	}(ContainerRow{})
	rows := make([]string, ContainerRows+1)
	one := strings.TrimSuffix(strings.TrimPrefix(row, `{"containers":[`), `],"type":"containers"}`)
	for i := range rows {
		rows[i] = one
	}
	long := strings.Repeat("a", ContainerTextBytes+1)
	big := strings.Repeat("A", (ContainerLogBytes+3)/3*4+4)
	for _, s := range []string{
		`{"type":"containers","containers":[` + strings.Join(rows, ",") + `]}`,
		strings.Replace(row, `"state":"running"`, `"state":"paused"`, 1),
		strings.Replace(row, `"state":"running"`, `"state":"Running"`, 1),
		strings.Replace(row, `"id":"`+containerID, `"id":"0123/56789abcdef`, 1),
		strings.Replace(row, `"id":"`+containerID, `"id":"../../../containers`, 1),
		strings.Replace(row, `"id":"`+containerID, `"id":"0123456789AB`, 1),
		strings.Replace(row, `"id":"`+containerID, `"id":"0123456789a`, 1),
		strings.Replace(row, `"id":"`+containerID, `"id":"`+strings.Repeat("a", 65), 1),
		strings.Replace(row, `"name":"web"`, `"name":"`+long+`"`, 1),
		strings.Replace(row, `"name":"web"`, `"name":"a\u001b[2Jb"`, 1),
		strings.Replace(row, `"name":"web"`, `"name":"a\nb"`, 1),
		strings.Replace(row, `"image":"docker.io/library/nginx:latest"`, `"image":"\u0085"`, 1),
		strings.Replace(row, `"exitCode":0`, `"exitCode":256`, 1),
		strings.Replace(row, `"exitCode":0`, `"exitCode":-2`, 1),
		strings.Replace(row, `"startedAt":1700000000`, `"startedAt":-1`, 1),
		strings.Replace(row, `,"state":"running"`, ``, 1),
		strings.Replace(row, `"state":"running"`, `"state":"running","pid":1`, 1),
		`{"type":"containers","containers":{}}`,
		`{"type":"containerLog","id":"` + containerID + `","sequence":0,"data":"` + big + `"}`,
		`{"type":"containerLog","id":"` + containerID + `","sequence":0,"data":""}`,
		`{"type":"containerLog","id":"` + containerID + `","sequence":0,"data":"aGVsbG8"}`,
		`{"type":"containerLog","id":"` + containerID + `","sequence":-1,"data":"aGk="}`,
		`{"type":"containerLog","id":"a/b","sequence":0,"data":"aGk="}`,
	} {
		if _, err := DecodeGuestControl([]byte(s)); err == nil {
			t.Errorf("accepted %.200s", s)
		}
	}
	for _, s := range []string{
		`{"type":"containerAction","id":"` + containerID + `/../x","action":"stop"}`,
		`{"type":"containerAction","id":"` + containerID + `","action":"kill"}`,
		`{"type":"containerAction","id":"` + containerID + `","action":""}`,
		`{"type":"containerAction","id":"` + containerID + `"}`,
		`{"type":"containerLogWatch","id":"x","on":true}`,
		`{"type":"containerLogWatch","id":"` + containerID + `","on":"yes"}`,
		`{"type":"containerWatch"}`,
		`{"type":"containerWatch","on":true,"id":"` + containerID + `"}`,
		`{"type":"containers","containers":[]}`,
	} {
		if _, err := DecodeHostControl([]byte(s)); err == nil {
			t.Errorf("accepted from the host %s", s)
		}
	}
	if _, err := DecodeGuestControl([]byte(`{"type":"containerAction","id":"` + containerID + `","action":"stop"}`)); err == nil {
		t.Error("containerAction taken from the guest")
	}
	if err := (ContainerLog{ID: containerID, Data: make([]byte, ContainerLogBytes+1)}).Validate(); err == nil {
		t.Error("a chunk over the limit validated")
	}
	if err := (ContainerLog{ID: containerID, Data: make([]byte, ContainerLogBytes)}).Validate(); err != nil {
		t.Errorf("a chunk at the limit: %v", err)
	}
	dup := `{"type":"containers","containers":[` + one + `,` + one + `]}`
	if _, err := DecodeGuestControl([]byte(dup)); err == nil {
		t.Error("accepted one id in two rows")
	}
	full := Containers{Rows: make([]ContainerRow, ContainerRows+1)}
	for i := range full.Rows {
		full.Rows[i] = containerRow(containerID)
	}
	if _, err := Marshal(full); err == nil {
		t.Error("an over-long list encoded")
	}
}

// TestContainersWorstCaseFits builds the largest containers message: every
// text at its bound in characters that JSON escapes. It must leave
// MessageRoom in its frame.
func TestContainersWorstCaseFits(t *testing.T) {
	text := strings.Repeat(`"`, ContainerTextBytes)
	m := Containers{Rows: make([]ContainerRow, ContainerRows)}
	for i := range m.Rows {
		m.Rows[i] = ContainerRow{ID: fmt.Sprintf("%064x", i), Name: text, Image: text,
			Ports: text, Project: text, State: "created", ExitCode: ContainerExitCodeMin, StartedAt: MaxSafeInteger}
	}
	out, err := Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	if len(out) > MaxPayload-MessageRoom {
		t.Fatalf("%d bytes", len(out))
	}
}

func TestCleanContainerText(t *testing.T) {
	for in, want := range map[string]string{
		"web\x1b[2J":   "web [2J",
		"a\u202eb":     `a\u{202E}b`,
		"a\nb c":       "a b c",
		"bad\xffbyte":  "bad�byte",
		"plain-name_1": "plain-name_1",
	} {
		if got := CleanContainerText(in); got != want {
			t.Errorf("CleanContainerText(%q) = %q, want %q", in, got, want)
		}
	}
	got := CleanContainerText(strings.Repeat("é", 300))
	if len(got) > ContainerTextBytes || !strings.HasSuffix(got, AccessReasonCutMark) {
		t.Errorf("cut to %d bytes: %q", len(got), got)
	}
}
