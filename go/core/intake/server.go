package intake

import (
	"context"
	"errors"
	"io"
	"log"
	"net/http"
	"strconv"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
)

// Backend is the core behind the wire. Every answer without an error means that what it speaks of is durable.
// An error that is no [Fault] is told to the keeper as unavailable, without its text.
type Backend interface {
	Hello(ctx context.Context, from Keeper, hello Hello) (Welcome, error)
	// Take writes the items that are new. With a Fault its Position says how far it came.
	Take(ctx context.Context, from Keeper, batch Batch) (Taken, error)
	// PutBody keeps a body of an event under its SHA-256 in hex. It refuses a content with another digest.
	PutBody(ctx context.Context, from Keeper, sha256 string, content io.Reader) error
	// PutFile keeps a file in the place of the one with its name.
	PutFile(ctx context.Context, from Keeper, kind, name string, content io.Reader) (File, error)
	OpenFile(ctx context.Context, from Keeper, kind, name string) (File, io.ReadCloser, error)
	Files(ctx context.Context, from Keeper) ([]File, error)
	// DropUpload takes an upload away that the machine has. want has its name, size and digest.
	DropUpload(ctx context.Context, from Keeper, want File) error
	// SignKeys gives the signed statement of the package runkey.
	SignKeys(ctx context.Context, from Keeper, request KeyRequest) ([]byte, error)
}

const (
	// silence is how long the other end may send or take nothing in the middle of a request.
	silence = time.Minute
	// perKeeper is how many requests of one run are served at one time.
	perKeeper = 16
	// readers is how many requests with items are read at one time: a tree of JSON takes many times the
	// memory of its text.
	readers     = 4
	contentType = "Content-Type"
	typeJSON    = "application/json"
	typeBytes   = "application/octet-stream"
	maxHello    = 4096
	maxKeyText  = 64 << 10
	jsonMessage = "the request is not in the form of the wire"
)

// status is what HTTP says beside a code. A keeper goes by the code.
var status = map[string]int{
	CodeUnavailable: http.StatusServiceUnavailable, CodeBusy: http.StatusTooManyRequests,
	CodeOldKeeper: http.StatusConflict, CodeOtherSpool: http.StatusConflict,
	CodeStartExpired: http.StatusConflict, CodeStartUnknown: http.StatusConflict, CodeHello: http.StatusConflict,
	CodeRestored: http.StatusConflict, CodeGap: http.StatusConflict, CodeCut: http.StatusInsufficientStorage,
	CodeRefused: http.StatusUnprocessableEntity, CodeMalformed: http.StatusBadRequest,
	CodeNotFound: http.StatusNotFound, CodeGone: http.StatusGone,
}

// Keepers finds the keeper that has a key, by the pin of the key. The operator says which one it is, and there is
// one for each run. False: no keeper of now has it. An error says that nobody can tell.
type Keepers func(ctx context.Context, pin string) (Keeper, bool, error)

type handler struct {
	Backend
	keepers Keepers
	reading chan struct{}

	mu     sync.Mutex
	active map[string]int
}

// Handler serves the wire over a backend. It needs a connection of the package session: it takes the keeper from
// the key of the other end and refuses a request without one.
func Handler(backend Backend, keepers Keepers) http.Handler {
	h := &handler{Backend: backend, keepers: keepers, reading: make(chan struct{}, readers), active: map[string]int{}}
	mux := http.NewServeMux()
	for pattern, serve := range map[string]func(*call) error{
		"POST /v1/hello":          h.hello,
		"POST /v1/items":          h.items,
		"PUT /v1/bodies/{name}":   h.body,
		"GET /v1/files":           h.files,
		"PUT /v1/files/{kind}":    h.putFile,
		"GET /v1/files/{kind}":    h.getFile,
		"DELETE /v1/files/upload": h.dropUpload,
		"POST /v1/keys":           h.keys,
	} {
		mux.HandleFunc(pattern, func(w http.ResponseWriter, r *http.Request) { h.serve(w, r, serve) })
	}
	return mux
}

// NewServer gives an HTTP server with the limits of the wire. Serve it with ServeTLS and two empty names.
func NewServer(backend Backend, prover *session.Prover, keepers Keepers, errorLog *log.Logger) *http.Server {
	known := func(ctx context.Context, pin string) bool {
		from, there, err := keepers(ctx, pin)
		// Whoever nobody can place now is let in to hear just that, and not that another keeper has taken over.
		return err != nil || there && from.valid()
	}
	return prover.Server(Handler(backend, keepers), known, errorLog)
}

// call is one request on its way.
type call struct {
	w    http.ResponseWriter
	r    *http.Request
	from Keeper
}

func (h *handler) serve(w http.ResponseWriter, r *http.Request, f func(*call) error) {
	c := &call{w: w, r: r}
	err := h.admit(c)
	if err == nil {
		defer h.leave(c.from.Run)
		err = f(c)
	}
	if err != nil {
		c.refuse(err)
	}
}

// admit finds out who calls, with every request: a connection can outlive the keeper that it was made for.
func (h *handler) admit(c *call) error {
	pin, ok := session.Caller(c.r)
	if !ok {
		return malformed("the keeper has proved no key")
	}
	from, there, err := h.keepers(c.r.Context(), pin)
	switch {
	case err != nil:
		// The key may be a stranger's, so it keeps no connection.
		c.w.Header().Set("Connection", "close")
		return &Fault{Code: CodeUnavailable, Message: "nobody can tell now which keeper has this key"}
	case !there || !from.valid():
		return &Fault{Code: CodeOldKeeper, Message: "this key is not the one of the keeper of a run"}
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.active[from.Run] >= perKeeper {
		return &Fault{Code: CodeBusy, Message: "too many requests of one run at one time"}
	}
	h.active[from.Run]++
	c.from = from
	return nil
}

func (h *handler) leave(run string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.active[run]--; h.active[run] <= 0 {
		delete(h.active, run)
	}
}

func (c *call) refuse(err error) {
	var fault *Fault
	if !errors.As(err, &fault) {
		fault = &Fault{Code: CodeUnavailable, Message: "the core cannot do this now"}
	}
	text, err := fault.bytes()
	if err != nil {
		text = []byte(`{"code":"` + CodeUnavailable + `","message":"","position":0}`)
	}
	code, known := status[fault.Code]
	if !known {
		code = http.StatusInternalServerError
	}
	// The rest of a body that was refused is not read.
	c.w.Header().Set("Connection", "close")
	c.answer(code, text)
}

func (c *call) answer(code int, text []byte) {
	_ = http.NewResponseController(c.w).SetWriteDeadline(time.Now().Add(silence))
	c.w.Header().Set(contentType, typeJSON)
	c.w.WriteHeader(code)
	_, _ = c.w.Write(text)
}

func (c *call) reply(text []byte, err error) error {
	if err != nil {
		return err
	}
	c.answer(http.StatusOK, text)
	return nil
}

// patient reads a body as long as something comes.
type patient struct {
	from    io.Reader
	control *http.ResponseController
}

func (p patient) Read(into []byte) (int, error) {
	if err := p.control.SetReadDeadline(time.Now().Add(silence)); err != nil {
		return 0, err
	}
	return p.from.Read(into)
}

func (c *call) content() io.Reader { return patient{c.r.Body, http.NewResponseController(c.w)} }

// json reads a small body as strict JSON.
func (c *call) json(limit int64) (record.Value, error) {
	text, err := io.ReadAll(io.LimitReader(c.content(), limit+1))
	if err != nil {
		return record.Value{}, malformed("the request ended too early")
	}
	value, err := record.Parse(text, int(limit))
	if err != nil {
		return record.Value{}, malformed(jsonMessage + ": " + err.Error())
	}
	return value, nil
}

func (h *handler) hello(c *call) error {
	value, err := c.json(maxHello)
	if err != nil {
		return err
	}
	hello, err := helloOf(value)
	if err != nil {
		return err
	}
	welcome, err := h.Hello(c.r.Context(), c.from, hello)
	if err != nil {
		return err
	}
	return c.reply(welcome.bytes())
}

func (h *handler) items(c *call) error {
	batch, err := h.batch(c)
	if err != nil {
		return err
	}
	taken, err := h.Take(c.r.Context(), c.from, batch)
	if err != nil {
		return err
	}
	return c.reply(taken.bytes())
}

func (h *handler) batch(c *call) (Batch, error) {
	text, err := io.ReadAll(io.LimitReader(c.content(), MaxBatch+1))
	if err != nil {
		return Batch{}, malformed("the request ended too early")
	}
	select {
	case h.reading <- struct{}{}:
		defer func() { <-h.reading }()
	case <-c.r.Context().Done():
		return Batch{}, c.r.Context().Err()
	}
	value, err := record.Parse(text, MaxBatch)
	if err != nil {
		return Batch{}, malformed(jsonMessage + ": " + err.Error())
	}
	return batchOf(value)
}

func (h *handler) body(c *call) error {
	name := c.r.PathValue("name")
	if !digest(name) {
		return malformed("a body has its SHA-256 in lower-case hex as its name")
	}
	if err := h.PutBody(c.r.Context(), c.from, name, c.content()); err != nil {
		return err
	}
	return c.reply([]byte("{}"), nil)
}

func digest(name string) bool { return len(name) == 64 && spool(name[:32]) && spool(name[32:]) }

func (h *handler) files(c *call) error {
	files, err := h.Files(c.r.Context(), c.from)
	if err != nil {
		return err
	}
	list := make([]record.Value, 0, len(files))
	for _, file := range files {
		list = append(list, file.value())
	}
	return c.reply(record.ObjectValue(record.Field("files", record.ArrayValue(list...))).Canonical())
}

// name takes the name of a file out of the query. It must be there once and alone.
func (c *call) name() (string, error) {
	query, err := queryOf(c.r)
	if err != nil {
		return "", err
	}
	return query, CheckName(query)
}

func queryOf(r *http.Request) (string, error) {
	values := r.URL.Query()
	if len(values) != 1 || len(values["name"]) != 1 {
		return "", malformed("the query has the one member name")
	}
	return values["name"][0], nil
}

func (h *handler) putFile(c *call) error {
	name, err := c.name()
	if err != nil {
		return err
	}
	kind := c.r.PathValue("kind")
	if kind != FileResult && kind != FileState {
		return malformed("a keeper writes a result or a state")
	}
	file, err := h.PutFile(c.r.Context(), c.from, kind, name, c.content())
	if err != nil {
		return err
	}
	return c.reply(file.value().Canonical())
}

// upload takes the name, the digest and the size of an upload out of the query.
func (c *call) upload() (File, error) {
	values := c.r.URL.Query()
	size, err := strconv.ParseInt(values.Get("size"), 10, 64)
	if len(values) != 3 || len(values["name"]) != 1 || len(values["sha384"]) != 1 || len(values["size"]) != 1 ||
		err != nil || size < 0 || !isSHA384(values.Get("sha384")) {
		return File{}, malformed("an upload is asked for by the name, the sha384 and the size that the request of the run declares")
	}
	return File{Kind: FileUpload, Name: values.Get("name"), SHA384: values.Get("sha384"), Size: size}, CheckName(values.Get("name"))
}

func isSHA384(text string) bool { return len(text) == 96 && digest(text[:64]) && spool(text[64:]) }

func (h *handler) getFile(c *call) (err error) {
	want := File{Kind: c.r.PathValue("kind")}
	switch want.Kind {
	case FileUpload:
		want, err = c.upload()
	case FileState:
		want.Name, err = c.name()
	default:
		err = malformed("a keeper reads an upload or a state")
	}
	if err != nil {
		return err
	}
	file, content, err := h.OpenFile(c.r.Context(), c.from, want.Kind, want.Name)
	if err != nil {
		return err
	}
	defer func() { _ = content.Close() }()
	by := file.By
	if file.By = (record.Actor{}); want.Kind == FileUpload && file != want {
		return &Fault{Code: CodeNotFound, Message: "the run has another upload under this name than the one that its request declares"}
	}
	c.w.Header().Set(contentType, typeBytes)
	c.w.Header().Set("Aviary-SHA384", file.SHA384)
	if by.ID != "" {
		c.w.Header().Set(session.ActorHeader, session.ActorText(by))
	}
	// No length stands in front: what was changed on the disk shows in the middle, and the connection is then
	// cut, so that nobody takes a part for the whole.
	control := http.NewResponseController(c.w)
	buffer := make([]byte, 64<<10)
	for {
		n, err := content.Read(buffer)
		if n > 0 {
			_ = control.SetWriteDeadline(time.Now().Add(silence))
			if _, err := c.w.Write(buffer[:n]); err != nil {
				panic(http.ErrAbortHandler)
			}
		}
		if err == io.EOF {
			return nil
		}
		if err != nil {
			panic(http.ErrAbortHandler)
		}
	}
}

func (h *handler) dropUpload(c *call) error {
	want, err := c.upload()
	if err != nil {
		return err
	}
	if err := h.DropUpload(c.r.Context(), c.from, want); err != nil {
		return err
	}
	return c.reply(record.ObjectValue().Canonical())
}

func (h *handler) keys(c *call) error {
	value, err := c.json(maxKeyText)
	if err != nil {
		return err
	}
	request, err := keyRequestOf(value)
	if err != nil {
		return err
	}
	return c.reply(h.SignKeys(c.r.Context(), c.from, request))
}
