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

// browserSampleHex holds the sample bytes of every browser message. The Swift
// side (BrowserMessageTests.swift) holds the same bytes, byte for byte, and
// decodes the guest ones and encodes the host ones.
var browserSampleHex = map[string]string{
	"tabs":          "00000108017b226167656e74546172676574223a2241314232222c2274616273223a5b7b226964223a2241314232222c226c6f6164696e67223a66616c73652c226f70656e65724964223a22222c227469746c65223a2269526176656e205c22686f6d655c22222c2275726c223a2268747470733a2f2f69726176656e2e696f2f227d2c7b226964223a2243334434222c226c6f6164696e67223a747275652c226f70656e65724964223a2241314232222c227469746c65223a225369676e20696e222c2275726c223a2268747470733a2f2f6578616d706c652e636f6d2f6c6f67696e227d5d2c2274797065223a2262726f7773657254616273222c22766965776564223a2243334434227d",
	"frame":         "00000049017b22686569676874223a3830302c22736571223a372c22746172676574223a2241314232222c2274797065223a2262726f777365724672616d65222c227769647468223a313238307d0000001702ffd8ffc00011080320050003012200021101031101ffd9",
	"focus":         "0000006e017b226175746f636f6d706c657465223a2263757272656e742d70617373776f7264222c22686f7374223a226578616d706c652e636f6d222c226b696e64223a22736563726574222c22746172676574223a2243334434222c2274797065223a2262726f77736572466f637573227d",
	"dialog":        "0000007a017b2264656661756c7450726f6d7074223a22726176656e222c226469616c6f6754797065223a2270726f6d7074222c226964223a226431222c226d657373616765223a224e616d653f5c6e506c65617365222c22746172676574223a2241314232222c2274797065223a2262726f777365724469616c6f67227d",
	"downloads":     "00000074017b226974656d73223a5b7b226279746573223a3531322c226964223a22672d31222c226e616d65223a227265706f72742e706466222c227374617465223a22696e50726f6772657373222c22746f74616c223a313032347d5d2c2274797065223a2262726f77736572446f776e6c6f616473227d",
	"event":         "00000077017b226163746f72223a226167656e74222c2264657461696c223a22222c226d6574686f64223a22506167652e6e61766967617465222c22746172676574223a2241314232222c2274797065223a2262726f777365724576656e74222c2275726c223a2268747470733a2f2f69726176656e2e696f2f227d",
	"console":       "00000095017b226c6576656c223a227761726e696e67222c226c696e65223a34322c22746172676574223a2241314232222c2274657874223a224661696c656420746f206c6f61645c6ec3a9222c227473223a313736353030303030303132332c2274797065223a2262726f77736572436f6e736f6c65222c2275726c223a2268747470733a2f2f69726176656e2e696f2f6170702e6a73227d",
	"watch":         "00000047017b226d6178486569676874223a3830302c226d61785769647468223a313238302c22746172676574223a2241314232222c2274797065223a2262726f777365725761746368227d",
	"mouse":         "00000088017b22627574746f6e223a226c656674222c22636c69636b436f756e74223a312c226576656e74223a226d6f75736550726573736564222c226b696e64223a226d6f757365222c226d6f64696669657273223a302c22746172676574223a2241314232222c2274797065223a2262726f77736572496e707574222c2278223a31302c2279223a32307d",
	"wheel":         "0000006b017b2264656c746158223a302c2264656c746159223a2d3132302c226b696e64223a22776865656c222c226d6f64696669657273223a382c22746172676574223a2241314232222c2274797065223a2262726f77736572496e707574222c2278223a31302c2279223a32307d",
	"key":           "0000008a017b22636f6465223a22456e746572222c226576656e74223a226b6579446f776e222c226b6579223a22456e746572222c226b6579436f6465223a31332c226b696e64223a226b6579222c226d6f64696669657273223a302c22746172676574223a2241314232222c2274657874223a225c72222c2274797065223a2262726f77736572496e707574227d",
	"text":          "00000045017b226b696e64223a2274657874222c22746172676574223a2241314232222c2274657874223a2268c3a96c6c6f222c2274797065223a2262726f77736572496e707574227d",
	"action":        "00000065017b22646f776e6c6f61644964223a22222c226b696e64223a226e61766967617465222c22746172676574223a2241314232222c2274797065223a2262726f77736572416374696f6e222c2275726c223a2268747470733a2f2f69726176656e2e696f2f227d",
	"answer":        "0000004b017b22616363657074223a747275652c226964223a226431222c2270726f6d707454657874223a22726176656e222c2274797065223a2262726f777365724469616c6f67416e73776572227d",
	"lock":          "0000002c017b2265706f6368223a332c2268656c64223a747275652c2274797065223a2262726f777365724c6f636b227d",
	"lockState":     "00000048017b2265706f6368223a332c2268656c64223a66616c73652c22726561736f6e223a22686f7374207175696574222c2274797065223a2262726f777365724c6f636b5374617465227d",
	"profile":       "00000029017b22616374696f6e223a2273617665222c2274797065223a2262726f7773657250726f66696c65227d",
	"chooser":       "0000005f017b22616363657074223a22696d6167652f2a2c2e706466222c226964223a226631222c226d756c7469706c65223a747275652c22746172676574223a2241314232222c2274797065223a2262726f7773657246696c6543686f6f736572227d",
	"auth":          "00000078017b22686f7374223a22696e7472616e65742e6578616d706c652e636f6d222c226964223a226131222c227265616c6d223a225374616666205c226f6e6c795c22222c22736368656d65223a226261736963222c22746172676574223a2241314232222c2274797065223a2262726f7773657241757468227d",
	"selection":     "00000046017b22746172676574223a2241314232222c2274657874223a226c696e65206f6e655c6e6c696e6520c3a9222c2274797065223a2262726f7773657253656c656374696f6e227d",
	"chooserAnswer": "00000074017b2263616e63656c223a66616c73652c226964223a226631222c227061746873223a5b222f686f6d652f6167656e742f446f776e6c6f6164732f612e706466222c222f776f726b2f6220632e706e67225d2c2274797065223a2262726f7773657246696c6543686f6f736572416e73776572227d",
	"chooserCancel": "00000046017b2263616e63656c223a747275652c226964223a226631222c227061746873223a5b5d2c2274797065223a2262726f7773657246696c6543686f6f736572416e73776572227d",
	"authAnswer":    "0000005b017b2263616e63656c223a66616c73652c226964223a226131222c2270617373776f7264223a227851332d7052372e6b222c2274797065223a2262726f7773657241757468416e73776572222c2275736572223a22726176656e227d",
	"copy":          "00000058017b22646f776e6c6f61644964223a22222c226b696e64223a22636f707953656c656374696f6e222c22746172676574223a2241314232222c2274797065223a2262726f77736572416374696f6e222c2275726c223a22227d",
}

// sampleBody is the smallest JPEG shape the check takes: SOI, a SOF0 of
// 1280 x 800 with three components, EOI.
var sampleBody = jpegWithSOF(0xC0, 1280, 800)

func jpegWithSOF(marker byte, width, height int) []byte {
	return []byte{0xFF, 0xD8, 0xFF, marker, 0x00, 0x11, 0x08,
		byte(height >> 8), byte(height), byte(width >> 8), byte(width),
		0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01, 0xFF, 0xD9}
}

func browserSamples() map[string]Message {
	return map[string]Message{
		"tabs": BrowserTabs{Tabs: []BrowserTab{
			{ID: "A1B2", Title: "iRaven \"home\"", URL: "https://iraven.io/", Loading: false},
			{ID: "C3D4", Title: "Sign in", URL: "https://example.com/login", Loading: true, OpenerID: "A1B2"},
		}, AgentTarget: "A1B2", Viewed: "C3D4"},
		"frame":  BrowserFrame{Target: "A1B2", Seq: 7, Width: 1280, Height: 800, Body: sampleBody},
		"focus":  BrowserFocus{Target: "C3D4", Kind: "secret", Autocomplete: "current-password", Host: "example.com"},
		"dialog": BrowserDialog{Target: "A1B2", ID: "d1", DialogType: "prompt", Message: "Name?\nPlease", DefaultPrompt: "raven"},
		"downloads": BrowserDownloads{Items: []BrowserDownload{
			{ID: "g-1", Name: "report.pdf", Bytes: 512, Total: 1024, State: "inProgress"},
		}},
		"event":         BrowserEvent{Actor: "agent", Method: "Page.navigate", Target: "A1B2", URL: "https://iraven.io/"},
		"console":       BrowserConsole{Target: "A1B2", Level: "warning", Text: "Failed to load\n\u00e9", URL: "https://iraven.io/app.js", Line: 42, TS: 1765000000123},
		"watch":         BrowserWatch{Target: "A1B2", MaxWidth: 1280, MaxHeight: 800},
		"mouse":         BrowserInput{Target: "A1B2", Kind: "mouse", Event: "mousePressed", X: 10, Y: 20, Button: "left", ClickCount: 1},
		"wheel":         BrowserInput{Target: "A1B2", Kind: "wheel", X: 10, Y: 20, DeltaY: -120, Modifiers: 8},
		"key":           BrowserInput{Target: "A1B2", Kind: "key", Event: "keyDown", Key: "Enter", Code: "Enter", Text: "\r", KeyCode: 13},
		"text":          BrowserInput{Target: "A1B2", Kind: "text", Text: "h\u00e9llo"},
		"action":        BrowserAction{Kind: "navigate", Target: "A1B2", URL: "https://iraven.io/"},
		"answer":        BrowserDialogAnswer{ID: "d1", Accept: true, PromptText: "raven"},
		"lock":          BrowserLock{Held: true, Epoch: 3},
		"lockState":     BrowserLockState{Held: false, Epoch: 3, Reason: "host quiet"},
		"profile":       BrowserProfile{Action: "save"},
		"chooser":       BrowserFileChooser{Target: "A1B2", ID: "f1", Multiple: true, Accept: "image/*,.pdf"},
		"auth":          BrowserAuth{Target: "A1B2", ID: "a1", Host: "intranet.example.com", Realm: "Staff \"only\"", Scheme: "basic"},
		"selection":     BrowserSelection{Target: "A1B2", Text: "line one\nline \u00e9"},
		"chooserAnswer": BrowserFileChooserAnswer{ID: "f1", Paths: []string{"/home/agent/Downloads/a.pdf", "/work/b c.png"}},
		"chooserCancel": BrowserFileChooserAnswer{ID: "f1", Cancel: true, Paths: []string{}},
		"authAnswer":    BrowserAuthAnswer{ID: "a1", User: "raven", Password: "xQ3-pR7.k"},
		"copy":          BrowserAction{Kind: "copySelection", Target: "A1B2"},
	}
}

func sampleBytes(t *testing.T, name string) []byte {
	t.Helper()
	b, err := hex.DecodeString(browserSampleHex[name])
	if err != nil || len(b) == 0 {
		t.Fatalf("sample %s: %v", name, err)
	}
	return b
}

func readOne(t *testing.T, m Message, b []byte) (Message, error) {
	t.Helper()
	if _, ok := m.(GuestBrowser); ok {
		return NewGuestBrowserReader(bytes.NewReader(b)).Read()
	}
	return NewHostBrowserReader(bytes.NewReader(b)).Read()
}

// Every sample encodes to its bytes and its bytes decode to it.
func TestBrowserSamplesRoundTrip(t *testing.T) {
	samples := browserSamples()
	if len(samples) != len(browserSampleHex) {
		t.Fatalf("%d samples, %d hex", len(samples), len(browserSampleHex))
	}
	for name, m := range samples {
		got, err := MarshalBrowser(m)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if !bytes.Equal(got, sampleBytes(t, name)) {
			t.Fatalf("%s: encoded %x", name, got)
		}
		back, err := readOne(t, m, got)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if !reflect.DeepEqual(back, m) {
			t.Fatalf("%s: decoded %#v", name, back)
		}
	}
}

// A stream of several messages reads in order and ends with io.EOF.
func TestBrowserStreamOfMessages(t *testing.T) {
	var stream []byte
	for _, name := range []string{"tabs", "frame", "focus", "frame", "event"} {
		stream = append(stream, sampleBytes(t, name)...)
	}
	r := NewGuestBrowserReader(bytes.NewReader(stream))
	for i := range 5 {
		if _, err := r.Read(); err != nil {
			t.Fatalf("message %d: %v", i, err)
		}
	}
	if _, err := r.Read(); !errors.Is(err, io.EOF) {
		t.Fatalf("end: %v", err)
	}
}

func bodyHeader(n int) []byte {
	return []byte{byte(n >> 24), byte(n >> 16), byte(n >> 8), byte(n), FrameTypeBrowserBody}
}

// Security: a picture over 8 MiB is refused when it is sent and when it is
// read, before its memory is reserved.
func TestBrowserBodyOverLimitIsRefused(t *testing.T) {
	big := make([]byte, BrowserBodyBytes+1)
	copy(big, sampleBody)
	if _, err := MarshalBrowser(BrowserFrame{Target: "A1B2", Seq: 1, Width: 1280, Height: 800, Body: big}); err == nil {
		t.Fatal("a body of 8 MiB + 1 was encoded")
	}
	exact := make([]byte, BrowserBodyBytes)
	copy(exact, sampleBody)
	ok, err := MarshalBrowser(BrowserFrame{Target: "A1B2", Seq: 1, Width: 1280, Height: 800, Body: exact})
	if err != nil {
		t.Fatalf("a body of exactly 8 MiB: %v", err)
	}
	if m, err := NewGuestBrowserReader(bytes.NewReader(ok)).Read(); err != nil || len(m.(BrowserFrame).Body) != BrowserBodyBytes {
		t.Fatalf("reading 8 MiB: %v", err)
	}
	frame := sampleBytes(t, "frame")
	header := frame[:len(frame)-len(sampleBody)-HeaderLength]
	stream := append(append([]byte{}, header...), bodyHeader(BrowserBodyBytes+1)...)
	// No body bytes follow: the length alone must be refused.
	counting := &countingReader{r: bytes.NewReader(stream)}
	_, err = NewGuestBrowserReader(counting).Read()
	var fe *FrameError
	if !errors.As(err, &fe) || !strings.Contains(err.Error(), "more than the limit") {
		t.Fatalf("over the limit: %v", err)
	}
}

// Security: an unknown message type or frame type closes the stream; the
// reader refuses every later call, even for a good message.
func TestBrowserUnknownTypeClosesTheStream(t *testing.T) {
	unknown, err := Frame{Type: FrameTypeJSON, Payload: []byte(`{"type":"browserShell"}`)}.Encode()
	if err != nil {
		t.Fatal(err)
	}
	cases := map[string][]byte{
		"unknown message": unknown,
		// A guest message type sent by the host.
		"wrong direction": sampleBytes(t, "tabs"),
		"frame type 3":    {0, 0, 0, 1, 0x03, 0x00},
		// A body frame on the host to guest stream.
		"host body": append(bodyHeader(len(sampleBody)), sampleBody...),
	}
	for name, first := range cases {
		stream := append(append([]byte{}, first...), sampleBytes(t, "lock")...)
		r := NewHostBrowserReader(bytes.NewReader(stream))
		_, err1 := r.Read()
		_, err2 := r.Read()
		if err1 == nil || err2 == nil || err1.Error() != err2.Error() {
			t.Fatalf("%s: %v then %v", name, err1, err2)
		}
	}
	guestCases := map[string][]byte{
		"unknown message": unknown,
		"wrong direction": sampleBytes(t, "lock"),
		"body alone":      append(bodyHeader(len(sampleBody)), sampleBody...),
		"frame then json": append(append([]byte{}, sampleBytes(t, "frame")[:HeaderLength+0x49]...), sampleBytes(t, "event")...),
		"frame then end":  sampleBytes(t, "frame")[:HeaderLength+0x49],
	}
	for name, first := range guestCases {
		stream := append(append([]byte{}, first...), sampleBytes(t, "event")...)
		r := NewGuestBrowserReader(bytes.NewReader(stream))
		_, err1 := r.Read()
		_, err2 := r.Read()
		if err1 == nil || err2 == nil || err1.Error() != err2.Error() {
			t.Fatalf("%s: %v then %v", name, err1, err2)
		}
	}
}

// Security: a header with a required member left out is refused, for every
// message.
func TestBrowserMissingFieldIsRefused(t *testing.T) {
	for name, m := range browserSamples() {
		members := m.members()
		for key := range members {
			cut := map[string]value{}
			for k, v := range members {
				if k != key {
					cut[k] = v
				}
			}
			cut["type"] = stringValue(m.Type())
			payload, err := encodeCanonical(objectValue(cut))
			if err != nil {
				t.Fatal(err)
			}
			if _, ok := m.(GuestBrowser); ok {
				_, err = DecodeGuestBrowser(payload)
			} else {
				_, err = DecodeHostBrowser(payload)
			}
			if err == nil || !strings.Contains(err.Error(), "missing field") {
				t.Fatalf("%s without %s: %v", name, key, err)
			}
		}
	}
}

func TestBrowserHeaderChecks(t *testing.T) {
	bad := []Message{
		BrowserFrame{Target: "A1B2", Seq: 1, Width: 0, Height: 1, Body: sampleBody},
		BrowserFrame{Target: "A1B2", Seq: 1, Width: 1, Height: 1, Body: []byte("GIF89a")},
		BrowserFrame{Target: "", Seq: 1, Width: 1, Height: 1, Body: sampleBody},
		BrowserTabs{Tabs: []BrowserTab{{ID: "A"}, {ID: "A"}}},
		BrowserTabs{Tabs: []BrowserTab{{ID: "A"}}, Viewed: "B"},
		BrowserTabs{Tabs: make([]BrowserTab, BrowserTabsMax+1)},
		BrowserTabs{Tabs: []BrowserTab{{ID: "A", Title: "a\u0007b"}}},
		BrowserFocus{Target: "A", Kind: "password"},
		BrowserDialog{Target: "A", ID: "d", DialogType: "alert", Message: strings.Repeat("x", BrowserDialogBytes+1)},
		BrowserDownloads{Items: []BrowserDownload{{ID: "g", Name: "../x", State: "completed"}}},
		BrowserDownloads{Items: []BrowserDownload{{ID: "g", Name: "x", Bytes: -1, State: "completed"}}},
		BrowserEvent{Actor: "root", Method: "Page.reload"},
		BrowserWatch{Target: "A", MaxWidth: BrowserFrameSide + 1, MaxHeight: 1},
		BrowserInput{Target: "A", Kind: "text", Text: ""},
		BrowserInput{Target: "A", Kind: "text", Text: "x", X: 3},
		BrowserInput{Target: "A", Kind: "mouse", Event: "keyDown", Button: "left"},
		BrowserInput{Target: "A", Kind: "wheel", DeltaY: BrowserWheelDelta + 1},
		BrowserInput{Target: "A", Kind: "drag"},
		BrowserAction{Kind: "navigate", Target: "A"},
		BrowserAction{Kind: "close"},
		BrowserAction{Kind: "reload", Target: "A", URL: "https://x/"},
		BrowserAction{Kind: "moveDownload", Target: "A", DownloadID: "g"},
		BrowserDialogAnswer{ID: ""},
		BrowserProfile{Action: "delete"},
	}
	for i, m := range bad {
		if _, err := MarshalBrowser(m); err == nil {
			t.Fatalf("case %d (%s) was encoded", i, m.Type())
		}
	}
	if _, err := MarshalBrowser(Heartbeat{Sequence: 1}); err == nil {
		t.Fatal("a control message went out on the browser port")
	}
	// An unknown member is refused too.
	payload := []byte(`{"held":true,"type":"browserLock","x":1}`)
	if _, err := DecodeHostBrowser(payload); err == nil {
		t.Fatal("an unknown member was taken")
	}
}

// Security: the JPEG's own SOF size must be the header's and at
// most BrowserFrameSide; a small body that claims a large picture is
// refused when sent and when read.
func TestBrowserForgedPictureSizeIsRefused(t *testing.T) {
	frame := func(w, h int64, body []byte) []byte {
		head, err := MarshalFrame(BrowserFrame{Target: "A1B2", Seq: 1, Width: w, Height: h})
		if err != nil {
			t.Fatal(err)
		}
		return append(append(head, bodyHeader(len(body))...), body...)
	}
	cases := map[string]struct {
		w, h int64
		body []byte
	}{
		"bomb under a small header": {1, 1, jpegWithSOF(0xC0, 65500, 65500)},
		"larger than the header":    {1280, 800, jpegWithSOF(0xC2, 1281, 800)},
		"over 4096":                 {4096, 4096, jpegWithSOF(0xC0, 4097, 4096)},
		"no SOF":                    {1280, 800, []byte{0xFF, 0xD8, 0xFF, 0xD9}},
		"scan before SOF":           {1280, 800, []byte{0xFF, 0xD8, 0xFF, 0xDA, 0x00, 0x02, 0xFF, 0xD9}},
		"segment cut short":         {1280, 800, []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x40, 0x00}},
		"DHT is not a SOF":          {1280, 800, jpegWithSOF(0xC4, 1280, 800)},
	}
	for name, c := range cases {
		if _, err := MarshalBrowser(BrowserFrame{Target: "A1B2", Seq: 1, Width: c.w, Height: c.h, Body: c.body}); err == nil {
			t.Fatalf("%s: encoded", name)
		}
		if _, err := NewGuestBrowserReader(bytes.NewReader(frame(c.w, c.h, c.body))).Read(); err == nil {
			t.Fatalf("%s: read", name)
		}
	}
	// An APP0 segment and fill bytes before the SOF are walked over.
	app := append([]byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, 0x4A, 0x46, 0xFF}, sampleBody[2:]...)
	if w, h, ok := JPEGSize(app); !ok || w != 1280 || h != 800 {
		t.Fatalf("APP0 then SOF: %d %d %v", w, h, ok)
	}
}

// Security: an Input.* step carries no typed text in its
// detail, on the way out and on the way in; a named key passes.
func TestBrowserEventDetailCarriesNoTypedText(t *testing.T) {
	typed := BrowserEvent{Actor: "person", Method: "Input.insertText", Target: "A1B2", Detail: "hunter2"}
	b, err := MarshalBrowser(typed)
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(b, []byte("hunter2")) {
		t.Fatal("typed text went on the wire")
	}
	payload := []byte(`{"actor":"person","detail":"a","method":"Input.dispatchKeyEvent","target":"A1B2","type":"browserEvent","url":""}`)
	m, err := DecodeGuestBrowser(payload)
	if err != nil || m.(BrowserEvent).Detail != "" {
		t.Fatalf("printable key detail kept: %#v %v", m, err)
	}
	files := []byte(`{"actor":"agent","detail":"id_rsa","method":"DOM.setFileInputFiles","target":"A1B2","type":"browserEvent","url":""}`)
	if m, err := DecodeGuestBrowser(files); err != nil || m.(BrowserEvent).Detail != "" {
		t.Fatalf("file name kept: %#v %v", m, err)
	}
	enter := []byte(`{"actor":"person","detail":"Enter","method":"Input.dispatchKeyEvent","target":"A1B2","type":"browserEvent","url":""}`)
	if m, err := DecodeGuestBrowser(enter); err != nil || m.(BrowserEvent).Detail != "Enter" {
		t.Fatalf("Enter: %#v %v", m, err)
	}
	other := []byte(`{"actor":"agent","detail":"loaded","method":"Page.navigate","target":"A1B2","type":"browserEvent","url":""}`)
	if m, err := DecodeGuestBrowser(other); err != nil || m.(BrowserEvent).Detail != "loaded" {
		t.Fatalf("Page.navigate: %#v %v", m, err)
	}
}

// Security: control, format and separator characters leave a
// download name; a leading dot is refused.
func TestBrowserDownloadNames(t *testing.T) {
	payload := []byte("{\"items\":[{\"bytes\":1,\"id\":\"g\",\"name\":\"invoice\u202Efdp.exe\u2028\",\"state\":\"completed\",\"total\":1}],\"type\":\"browserDownloads\"}")
	m, err := DecodeGuestBrowser(payload)
	if err != nil {
		t.Fatal(err)
	}
	if got := m.(BrowserDownloads).Items[0].Name; got != "invoicefdp.exe" {
		t.Fatalf("name %q", got)
	}
	for _, name := range []string{".envrc", "\u202E.npmrc", "..", "a/b", "\u200B"} {
		d := BrowserDownloads{Items: []BrowserDownload{{ID: "g", Name: name, State: "completed"}}}
		if _, err := MarshalBrowser(d); err == nil {
			t.Fatalf("%q was taken", name)
		}
	}
}

// The refused frames shared with the Swift side. Each must be refused
// with an error that holds the fixture's text.
func TestBrowserSharedRefusedFixture(t *testing.T) {
	data, err := os.ReadFile(filepath.Join(fixtureDir, "browser", "refused.json"))
	if err != nil {
		t.Fatal(err)
	}
	var cases []struct {
		Name  string `json:"name"`
		Hex   string `json:"hex"`
		Error string `json:"error"`
	}
	if err := json.Unmarshal(data, &cases); err != nil || len(cases) == 0 {
		t.Fatalf("fixture: %v", err)
	}
	for _, c := range cases {
		b, err := hex.DecodeString(c.Hex)
		if err != nil {
			t.Fatalf("%s: %v", c.Name, err)
		}
		r := NewGuestBrowserReader(bytes.NewReader(b))
		for err == nil {
			_, err = r.Read()
		}
		if errors.Is(err, io.EOF) || !strings.Contains(strings.ToLower(err.Error()), strings.ToLower(c.Error)) {
			t.Errorf("%s: %v", c.Name, err)
		}
	}
}

// A chooser answer with a path that is not clean or holds "..", with
// cancel and paths, or without both, is refused on the wire.
func TestBrowserChooserAnswerRefused(t *testing.T) {
	for name, m := range map[string]BrowserFileChooserAnswer{
		"dot dot":          {ID: "f1", Paths: []string{"/work/../etc/shadow"}},
		"trailing dot dot": {ID: "f1", Paths: []string{"/work/.."}},
		"relative":         {ID: "f1", Paths: []string{"work/a"}},
		"not clean":        {ID: "f1", Paths: []string{"/work//a"}},
		"newline":          {ID: "f1", Paths: []string{"/work/a\nb"}},
		"cancel and path":  {ID: "f1", Cancel: true, Paths: []string{"/work/a"}},
		"no path":          {ID: "f1", Paths: []string{}},
	} {
		if _, err := MarshalBrowser(m); err == nil {
			t.Errorf("%s: taken", name)
		}
	}
	payload := []byte(`{"cancel":false,"id":"f1","paths":["/home/agent/Downloads/../../../etc/shadow"],"type":"browserFileChooserAnswer"}`)
	if _, err := DecodeHostBrowser(payload); err == nil {
		t.Fatal("a path with .. was decoded")
	}
}

// An auth answer that cancels carries no user or password; a
// selection over the cap is refused on the wire (the guest cuts it first).
func TestBrowserAuthAndSelectionLimits(t *testing.T) {
	if _, err := MarshalBrowser(BrowserAuthAnswer{ID: "a1", Cancel: true, Password: "x"}); err == nil {
		t.Fatal("cancel with a password was taken")
	}
	long := BrowserSelection{Target: "A1B2", Text: strings.Repeat("a", BrowserSelectionBytes+1)}
	if _, err := MarshalBrowser(long); err == nil {
		t.Fatal("a selection over the cap was taken")
	}
	long.Text = long.Text[:BrowserSelectionBytes]
	if _, err := MarshalBrowser(long); err != nil {
		t.Fatalf("a selection at the cap: %v", err)
	}
	for _, scheme := range []string{"", "Basic realm", "b\u00e4sic"} {
		if _, err := MarshalBrowser(BrowserAuth{Target: "A1B2", ID: "a1", Host: "h", Scheme: scheme}); err == nil {
			t.Errorf("scheme %q taken", scheme)
		}
	}
}
