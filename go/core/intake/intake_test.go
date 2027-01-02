package intake

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"reflect"
	"strings"
	"sync"
	"testing"

	"github.com/iRavenIO/aviary/go/core/internal/testkeys"
	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
)

const (
	run     = "run_01HZ0000000000000000000000"
	another = "run_01HZ0000000000000000000001"
	aSpool  = "6f1d9e4b6a100192f0c47b3a7c1e8a52"
)

func must[T any](value T, err error) T {
	if err != nil {
		panic(err)
	}
	return value
}

// memory is a backend that remembers what came.
type memory struct {
	by      record.Actor // who sent the uploads
	mu      sync.Mutex
	from    []Keeper
	batches []Batch
	files   map[string][]byte
	fault   error
	// broken: a file that is read ends in an error after its first half.
	broken bool
}

func (m *memory) saw(from Keeper) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.from = append(m.from, from)
	return m.fault
}

func (m *memory) Hello(_ context.Context, from Keeper, hello Hello) (Welcome, error) {
	return Welcome{Sender: "s", State: RunEnded, EndState: "interrupted", EndReason: "time_limit", Position: hello.Acknowledged, Quota: 5, Used: 4, Cut: CutQuota}, m.saw(from)
}

func (m *memory) Take(_ context.Context, from Keeper, batch Batch) (Taken, error) {
	m.batches = append(m.batches, batch)
	return Taken{Position: batch.First + int64(len(batch.Items)) - 1}, m.saw(from)
}

func (m *memory) PutBody(_ context.Context, from Keeper, name string, content io.Reader) error {
	data, err := io.ReadAll(content)
	if err != nil {
		return err
	}
	if sum := sha256.Sum256(data); hex.EncodeToString(sum[:]) != name {
		return &Fault{Code: CodeMalformed, Message: "another content"}
	}
	return m.saw(from)
}

func (m *memory) PutFile(_ context.Context, from Keeper, kind, name string, content io.Reader) (File, error) {
	data, err := io.ReadAll(content)
	if err != nil {
		return File{}, err
	}
	m.files[kind+"/"+name] = data
	return m.file(kind, name), m.saw(from)
}

func (m *memory) file(kind, name string) File {
	data := m.files[kind+"/"+name]
	sum := sha512.Sum384(data)
	return File{Kind: kind, Name: name, Size: int64(len(data)), SHA384: hex.EncodeToString(sum[:])}
}

func (m *memory) OpenFile(_ context.Context, from Keeper, kind, name string) (File, io.ReadCloser, error) {
	data, there := m.files[kind+"/"+name]
	if !there {
		return File{}, nil, &Fault{Code: CodeNotFound, Message: "no such file"}
	}
	var content io.Reader = bytes.NewReader(data)
	if m.broken {
		content = io.MultiReader(bytes.NewReader(data[:len(data)/2]), failing{})
	}
	file := m.file(kind, name)
	file.By = m.by
	return file, io.NopCloser(content), m.saw(from)
}

type failing struct{}

func (failing) Read([]byte) (int, error) { return 0, errors.New("the disk gave something else") }

func (m *memory) Files(_ context.Context, from Keeper) ([]File, error) {
	return []File{m.file(FileUpload, "in.tar")}, m.saw(from)
}

func (m *memory) DropUpload(_ context.Context, from Keeper, want File) error {
	if m.file(FileUpload, want.Name) != want {
		return &Fault{Code: CodeNotFound, Message: "no such file"}
	}
	delete(m.files, FileUpload+"/"+want.Name)
	return m.saw(from)
}

func (m *memory) SignKeys(context.Context, Keeper, KeyRequest) ([]byte, error) {
	return []byte(`{"a":1}`), nil
}

type world struct {
	backend     *memory
	address     string
	fingerprint string
	// keepers is what the operator says: a pin and its keeper.
	keepers *sync.Map
}

func serve(t *testing.T) world {
	t.Helper()
	signers, identity := testkeys.New()
	prover := must(session.NewProver(identity, func(s runkey.CoreStatement) ([]byte, error) { return runkey.SignCore(s, signers...) }, nil))
	w := world{backend: &memory{files: map[string][]byte{}}, keepers: &sync.Map{}, fingerprint: identity.Fingerprint()}
	server := NewServer(w.backend, prover, w.keeper, log.New(io.Discard, "", 0))
	listener := must(net.Listen("tcp", "127.0.0.1:0"))
	go func() { _ = server.ServeTLS(listener, "", "") }()
	t.Cleanup(func() { _ = server.Close() })
	w.address = listener.Addr().String()
	return w
}

func (w world) keeper(_ context.Context, pin string) (Keeper, bool, error) {
	switch found, _ := w.keepers.Load(pin); known := found.(type) {
	case Keeper:
		return known, true, nil
	case error:
		return Keeper{}, false, known
	}
	return Keeper{}, false, nil
}

func (w world) client(t *testing.T, from Keeper) *Client {
	t.Helper()
	own := must(session.NewKey())
	w.keepers.Store(session.PinOf(own.Leaf), from)
	c := NewClient(w.address, own, w.fingerprint)
	t.Cleanup(c.Close)
	return c
}

func whole64(v int64) *int64 { return &v }

func items() []Item {
	id := "toolu_1"
	hostile := must(record.ParsePlain([]byte(`{"ünicode":null,"big":12345678901234567890,"a":1,"a":2}`), 1000))
	person := record.Actor{Kind: "person", ID: "alice@example.com", VouchedBy: "odin", VoucherID: "inst_1"}
	return []Item{
		{Kind: ItemStart, Actor: person, Start: record.Start{HeartbeatSeconds: 60,
			Policy: &record.Policy{ID: "p", Version: "1", Source: "forseti", SHA384: strings.Repeat("a", 96)}}},
		{Kind: ItemStart, Actor: record.Actor{Kind: "system", VouchedBy: "cluster"}, Start: record.Start{HeartbeatSeconds: 60, NoPolicy: true}},
		{Kind: ItemHeartbeat},
		{Kind: ItemEvent, Parent: 7, Event: record.Event{Kind: "net", Origin: "host.gateway", Trust: "host", Outcome: "ok",
			Summary: "café", Ts: -5, EndTs: whole64(9), ToolUseID: &id, Actor: &person, Attrs: hostile,
			Blobs: []record.Blob{{Part: "requestBody", Name: strings.Repeat("a", 64)}}}},
		{Kind: ItemEvent, Event: record.Event{Kind: "dns", Origin: "host.gateway", Trust: "guest", Outcome: "ok", Ts: 1}},
		{Kind: ItemLoss, Loss: &record.Loss{What: "queue", Count: 3, FromTs: 1, ToTs: 2, Reason: "full"}},
		{Kind: ItemInterrupt},
		{Kind: ItemInterrupt, Loss: &record.Loss{What: "batch", Count: 1, FromTs: 1, Reason: "lost"}},
		{Kind: ItemEnd, End: record.End{State: "failed", Reason: "machine_lost", Actor: &person, Summary: "x"}},
		{Kind: ItemEnd, End: record.End{State: "failed", Reason: "not_started", Failure: "not_offered", FailureText: "It is not here."}},
		{Kind: ItemEnd, End: record.End{State: "completed"}},
	}
}

func TestEverythingArrivesAsItWasSent(t *testing.T) {
	w := serve(t)
	from := Keeper{Run: run, Number: 3}
	c, ctx := w.client(t, from), t.Context()
	welcome, err := c.Hello(ctx, Hello{Spool: aSpool, Acknowledged: 4})
	if want := (Welcome{Sender: "s", State: RunEnded, EndState: "interrupted", EndReason: "time_limit", Position: 4, Quota: 5, Used: 4, Cut: CutQuota}); err != nil || welcome != want {
		t.Fatalf("%+v %v", welcome, err)
	}
	sent := Batch{Spool: aSpool, First: 5, Items: items()}
	taken, err := c.Send(ctx, sent)
	if err != nil || taken.Position != 15 || taken.Cut != "" {
		t.Fatalf("%+v %v", taken, err)
	}
	if got := w.backend.batches[0]; !reflect.DeepEqual(got, sent) {
		t.Errorf("came:\n%+v\nsent:\n%+v", got, sent)
	}
	body := make([]byte, 3<<20)
	_, _ = rand.Read(body)
	sum := sha256.Sum256(body)
	if err := c.PutBody(ctx, hex.EncodeToString(sum[:]), bytes.NewReader(body)); err != nil {
		t.Error(err)
	}
	name := "../ä/\" ?&name=b\\n"
	if file, err := c.PutFile(ctx, FileState, name, bytes.NewReader(body)); err != nil || file.Name != name || file.Size != int64(len(body)) {
		t.Errorf("%+v %v", file, err)
	}
	back := must(c.OpenFile(ctx, FileState, name))
	if got, err := io.ReadAll(back); err != nil || !bytes.Equal(got, body) {
		t.Error("the file came back as another", err)
	}
	_ = back.Close()
	if files, err := c.Files(ctx); err != nil || len(files) != 1 || files[0].Kind != FileUpload {
		t.Errorf("%+v %v", files, err)
	}
	if text, err := c.SignKeys(ctx, KeyRequest{Seconds: 1}); err != nil || string(text) != `{"a":1}` {
		t.Errorf("%s %v", text, err)
	}
	for _, saw := range w.backend.from {
		if saw != from {
			t.Errorf("the core saw %+v", saw)
		}
	}
}

func TestARefusalKeepsItsCodeAndAnErrorItsSecret(t *testing.T) {
	w := serve(t)
	c, batch := w.client(t, Keeper{Run: run, Number: 1}), Batch{Spool: aSpool, First: 1, Items: []Item{{Kind: ItemHeartbeat}}}
	w.backend.fault = &Fault{Code: CodeGap, Message: "m", Position: 8}
	_, err := c.Send(t.Context(), batch)
	var fault *Fault
	if !errors.As(err, &fault) || *fault != (Fault{Code: CodeGap, Message: "m", Position: 8}) || !IsCode(err, CodeGap) || IsCode(err, CodeCut) {
		t.Errorf("%v", err)
	}
	w.backend.fault = errors.New("/var/lib/aviary/secret is missing")
	if _, err = c.Send(t.Context(), batch); !IsCode(err, CodeUnavailable) || strings.Contains(err.Error(), "secret") {
		t.Errorf("%v", err)
	}
}

func TestAFileThatBreaksOnItsWayIsNoFile(t *testing.T) {
	w := serve(t)
	c := w.client(t, Keeper{Run: run, Number: 1})
	w.backend.files["upload/in.tar"], w.backend.broken = make([]byte, 1<<20), true
	whole := w.backend.file(FileUpload, "in.tar")
	content := must(c.OpenUpload(t.Context(), "in.tar", whole.Size, "sha384:"+whole.SHA384))
	if n, err := io.Copy(io.Discard, content); err == nil {
		t.Errorf("%d bytes were taken for the whole", n)
	}
	if _, err := c.OpenUpload(t.Context(), "other", whole.Size, "sha384:"+whole.SHA384); !IsCode(err, CodeNotFound) {
		t.Error(err)
	}
	if _, err := c.OpenFile(t.Context(), FileResult, "in.tar"); !IsCode(err, CodeMalformed) {
		t.Error("a keeper read a result", err)
	}
	if _, err := c.PutFile(t.Context(), FileUpload, "in.tar", strings.NewReader("")); !IsCode(err, CodeMalformed) {
		t.Error("a keeper wrote an upload", err)
	}
	// A sender that breaks off in the middle gave nothing.
	_, err := c.PutFile(t.Context(), FileState, "s", io.MultiReader(strings.NewReader("half"), failing{}))
	if _, there := w.backend.files["state/s"]; err == nil || there {
		t.Error("half a file was kept", err)
	}
}

// Who may not speak. Every case must end in the handshake, before the backend sees anything.
func TestAStrangerIsNotHeard(t *testing.T) {
	w := serve(t)
	hello := func(says any) error {
		own := must(session.NewKey())
		if says != nil {
			w.keepers.Store(session.PinOf(own.Leaf), says)
		}
		c := NewClient(w.address, own, w.fingerprint)
		defer c.Close()
		_, err := c.Hello(t.Context(), Hello{Spool: aSpool})
		return err
	}
	if err := hello(Keeper{Run: run, Number: 1}); err != nil {
		t.Fatal(err)
	}
	for name, says := range map[string]any{
		"a key that nobody knows": nil,
		"the number 0":            Keeper{Run: run},
		"no run":                  Keeper{Run: "run_1", Number: 1},
		"nobody can tell":         errors.New("the API server does not answer"),
	} {
		if err := hello(says); err == nil {
			t.Errorf("%s: heard", name)
		}
	}
	if got := len(w.backend.from); got != 1 {
		t.Errorf("the backend saw %d strangers", got-1)
	}
}

// The operator named another keeper while the connection of the old one is open.
func TestAKeeperLosesItsPlaceInTheMiddleOfAConnection(t *testing.T) {
	w := serve(t)
	own := must(session.NewKey())
	pin := session.PinOf(own.Leaf)
	w.keepers.Store(pin, Keeper{Run: run, Number: 1})
	c := NewClient(w.address, own, w.fingerprint)
	defer c.Close()
	say := func() error { _, err := c.Hello(t.Context(), Hello{Spool: aSpool}); return err }
	if err := say(); err != nil {
		t.Fatal(err)
	}
	w.keepers.Store(pin, errors.New("no answer"))
	if err := say(); !IsCode(err, CodeUnavailable) {
		t.Errorf("nobody could tell: %v", err)
	}
	// The refusal closed that connection. The next one is open when the keeper loses its place.
	w.keepers.Store(pin, Keeper{Run: run, Number: 1})
	if err := say(); err != nil {
		t.Fatal(err)
	}
	w.keepers.Delete(pin)
	if err := say(); !IsCode(err, CodeOldKeeper) || len(w.backend.from) != 2 {
		t.Errorf("the keeper had lost its place: %v", err)
	}
}

func TestAMessageInAnotherFormIsRefused(t *testing.T) {
	w := serve(t)
	c := w.client(t, Keeper{Run: run, Number: 1})
	batch := func(item string) string { return `{"first":1,"items":[` + item + `],"spool":"` + aSpool + `"}` }
	event := `"kind":"net","origin":"host.gateway","outcome":"ok","summary":"","trust":"host","ts":1,"type":"event"`
	if _, err := c.ask(t.Context(), "POST", "items", strings.NewReader(batch(`{`+event+`}`))); err != nil {
		t.Fatal(err)
	}
	took := len(w.backend.batches)
	for name, body := range map[string]string{
		"a run beside it":     `{"first":1,"items":[{"type":"heartbeat"}],"run":"` + another + `","spool":"` + aSpool + `"}`,
		"a member too much":   batch(`{"type":"heartbeat","x":1}`),
		"a number for seq":    batch(`{` + event + `,"seq":4}`),
		"a sender":            batch(`{` + event + `,"device_id":"x"}`),
		"a name twice":        batch(`{"type":"heartbeat","type":"end"}`),
		"null":                batch(`{` + event + `,"actor":null}`),
		"attrs as an object":  batch(`{` + event + `,"attrs":{}}`),
		"attrs that is none":  batch(`{` + event + `,"attrs":"{"}`),
		"a digest of its own": batch(`{` + event + `,"blobs":[{"part":"a","sha256":"b","sha384":"c"}]}`),
		"an unknown item":     batch(`{"type":"seal"}`),
		"a start of nobody":   batch(`{"heartbeat":60,"type":"start"}`),
		"a loss of nothing":   batch(`{"type":"loss"}`),
		"a reason of nobody":  batch(`{"reason":"bored","state":"failed","type":"end"}`),
		"the older member":    batch(`{"state":"failed","time_limit":true,"type":"end"}`),
		"a parent below 0":    batch(`{` + event + `,"parent":-1}`),
		"no items":            batch(``),
		"too many items":      batch(strings.TrimSuffix(strings.Repeat(`{"type":"heartbeat"},`, MaxItems+1), ",")),
		"the position 0":      strings.Replace(batch(`{"type":"heartbeat"}`), `"first":1`, `"first":0`, 1),
		"another spool form":  strings.Replace(batch(`{"type":"heartbeat"}`), aSpool, strings.ToUpper(aSpool), 1),
		"something behind it": batch(`{"type":"heartbeat"}`) + "{}",
		"too long":            batch(`{"type":"heartbeat"}`) + strings.Repeat(" ", MaxBatch),
	} {
		if _, err := c.ask(t.Context(), "POST", "items", strings.NewReader(body)); !IsCode(err, CodeMalformed) {
			t.Errorf("%s: %v", name, err)
		}
	}
	if len(w.backend.batches) != took {
		t.Error("the backend saw one of them")
	}
	for _, path := range []string{"files/state", "files/state?name=", "files/state?name=a&name=b", "files/state?name=a&run=b",
		"files/state?name=%ff", "files/state?name=" + strings.Repeat("a", MaxName+1), "bodies/abc", "bodies/" + strings.Repeat("A", 64)} {
		if _, err := c.ask(t.Context(), "PUT", path, strings.NewReader("")); !IsCode(err, CodeMalformed) {
			t.Errorf("%s: %v", path, err)
		}
	}
	if _, err := c.Send(t.Context(), Batch{Spool: aSpool, First: 1, Items: make([]Item, MaxItems+1)}); err == nil {
		t.Error("the client sent more than the wire takes")
	}
}

func TestOneRunCannotTakeEveryPlace(t *testing.T) {
	var says Keeper
	h := &handler{keepers: func(context.Context, string) (Keeper, bool, error) { return says, true, nil }, active: map[string]int{}}
	own := must(session.NewKey())
	request := func(k Keeper) *call {
		says = k
		return &call{r: (&http.Request{TLS: &tls.ConnectionState{PeerCertificates: []*x509.Certificate{own.Leaf}}}).WithContext(t.Context())}
	}
	for range perKeeper {
		if err := h.admit(request(Keeper{Run: run, Number: 1})); err != nil {
			t.Fatal(err)
		}
	}
	if err := h.admit(request(Keeper{Run: run, Number: 2})); !IsCode(err, CodeBusy) {
		t.Error(err)
	}
	if err := h.admit(request(Keeper{Run: another, Number: 1})); err != nil {
		t.Error(err)
	}
	h.leave(run)
	if err := h.admit(request(Keeper{Run: run, Number: 1})); err != nil {
		t.Error(err)
	}
}

func TestNamesOfFiles(t *testing.T) {
	for _, name := range []string{"a", "a b/c", "\u06a9\u0648\u0634\u0627", strings.Repeat("x", MaxName)} {
		if err := CheckName(name); err != nil {
			t.Errorf("%q: %v", name, err)
		}
	}
	for _, name := range []string{"", "a\nb", "a\x00", "\x1b[2J", "\u0085", "\x7f", "\xff", strings.Repeat("x", MaxName+1)} {
		if CheckName(name) == nil {
			t.Errorf("%q is a name", name)
		}
	}
}

// A keeper gets the upload that the request of its run declares, and no other one that lies there under the name.
func TestAnUploadIsTheOneOfTheRequest(t *testing.T) {
	w := serve(t)
	c := w.client(t, Keeper{Run: run, Number: 1})
	w.backend.files["upload/files"] = []byte("the workspace")
	sum := sha512.Sum384([]byte("the workspace"))
	right, wrong := hex.EncodeToString(sum[:]), strings.Repeat("ab", 48)
	content := must(c.OpenUpload(t.Context(), "files", 13, "sha384:"+right))
	if text, err := io.ReadAll(content); err != nil || string(text) != "the workspace" {
		t.Errorf("%s %v", text, err)
	}
	for name, err := range map[string]error{
		"another digest": second(c.OpenUpload(t.Context(), "files", 13, "sha384:"+wrong)),
		"another size":   second(c.OpenUpload(t.Context(), "files", 12, "sha384:"+right)),
	} {
		if !IsCode(err, CodeNotFound) {
			t.Error(name, err)
		}
	}
	for _, by := range []record.Actor{{}, {Kind: "person", ID: "Zoë", VouchedBy: "cluster"}} {
		w.backend.by = by
		content := must(c.OpenUpload(t.Context(), "files", 13, "sha384:"+right))
		if got, known := SenderOf(content); got != by || known != (by.ID != "") {
			t.Errorf("%+v %v", got, known)
		}
		_ = content.Close()
	}
	if err := c.DropUpload(t.Context(), "files", 13, "sha384:"+wrong); !IsCode(err, CodeNotFound) || len(w.backend.files) != 1 {
		t.Error("another one went", err)
	}
	if _, err := c.ask(t.Context(), "DELETE", "files/upload?name=files", nil); !IsCode(err, CodeMalformed) || len(w.backend.files) != 1 {
		t.Error("it went without its digest", err)
	}
	if err := c.DropUpload(t.Context(), "files", 13, "sha384:"+right); err != nil || len(w.backend.files) != 0 {
		t.Error(err)
	}
	for name, query := range map[string]string{
		"no digest": "name=files", "no size": "name=files&sha384=" + right, "twice": "name=files&name=files&size=13&sha384=" + right,
		"another form": "name=files&size=13&sha384=sha384:" + right, "below 0": "name=files&size=-13&sha384=" + right,
	} {
		if _, err := c.ask(t.Context(), "GET", "files/upload?"+query, nil); !IsCode(err, CodeMalformed) {
			t.Error(name, err)
		}
	}
	for _, digest := range []string{right, "", "sha384:ab"} {
		if _, err := c.OpenUpload(t.Context(), "files", 13, digest); err == nil {
			t.Error("it was asked for without a digest:", digest)
		}
	}
	// The keeper does not take the core's word for the bytes either.
	for name, sent := range map[string]string{"others": "the wOrkspace", "fewer": "the work", "more": "the workspace and a lot more"} {
		one := &checked{from: io.NopCloser(strings.NewReader(sent)), sum: sha512.New384(), want: right, size: 13}
		if text, err := io.ReadAll(one); err == nil || len(text) > 13 {
			t.Error(name, "bytes were taken", len(text), err)
		}
	}
}

func second(_ io.ReadCloser, err error) error { return err }
