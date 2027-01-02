// Package runapi is the core's part of the run API (api/run/v1): what a person or a program asks about the log and the
// result of a run, during it and after it.
//
// Who asks is the key of its connection and nothing else. No member, header or path says who somebody is.
package runapi

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/cluster"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

// Directory says what a key may do, and which runs have an object. [cluster.Directory] is one.
type Directory interface {
	Accesses(ctx context.Context, pin string) ([]cluster.Access, error)
	Runs(ctx context.Context) (cluster.Listing, error)
}

const (
	maxBody = 1 << 20
	// slow is how long a client may take nothing before its connection is closed.
	slow = 60 * time.Second
	// keepEvery is the time between two signs of life in a stream. The access is looked at as often.
	keepEvery = 15 * time.Second
	// runStreams and allStreams are how many follow at one time, for one run and for all.
	runStreams = 16
	// runOrders is how many stops and extensions one person may have on their way to one run.
	runOrders  = 4
	allStreams = 256
	// personStreams and personWork are a quarter of all places, for one person with however many keys and runs. The core
	// has 8 places for exports.
	personStreams = allStreams / 4
	personWork    = 2
	// pageBytes and streamBytes bound the records that stand in memory for one answer.
	pageBytes   = 2 << 20
	streamBytes = 256 << 10
)

// API answers the calls. Its fields are set before the first one.
type API struct {
	Core      *core.Core
	Directory Directory
	// Dial makes a proven connection to the keeper with a key; see [session.Prover.Open]. Nil: no call goes on to a keeper.
	Dial func(ctx context.Context, address, key string) (net.Conn, error)
	// Log hears of faults of the core. Nil: nobody.
	Log *slog.Logger
	// Slow and Keep take the place of the usual times, for a test.
	Slow, Keep time.Duration

	mu      sync.Mutex
	streams map[string]int
	all     int
	// people is how many follow for one person, and work how many checks and exports he has.
	people, work map[string]int
	// orders is how many stops and extensions of one person are on their way to the keeper of one run.
	orders map[string]int
	quit   chan struct{} // closed when the server ends; nil for a handler without a server
}

// NewServer gives the server of the calls for whoever has an access. Serve it with ServeTLS and two empty names.
func NewServer(api *API, prover *session.Prover, errorLog *log.Logger) *http.Server {
	known := func(ctx context.Context, pin string) bool {
		found, err := api.Directory.Accesses(ctx, pin)
		// Whoever nobody can place now is let in to hear just that.
		return err != nil || len(found) > 0
	}
	api.quit = make(chan struct{})
	server := prover.Server(api, known, errorLog)
	// One that follows would hold an orderly end for ever.
	server.RegisterOnShutdown(sync.OnceFunc(func() { close(api.quit) }))
	return server
}

// call is one request on its way.
type call struct {
	*API
	w    http.ResponseWriter
	r    *http.Request
	name string // the id of the request
	pin  string
	run  string
	// access is the one that allows this call.
	access cluster.Access
	known  core.Known
	there  bool
}

func refuse(code run.Code, message string, details map[string]any) error {
	return &run.Error{Code: code, Message: message, Details: details}
}

// toKeeper are the calls that go on to the keeper of the run.
var toKeeper = []string{"GET sealing-key", "GET line", "PUT secrets/*", "GET terminal", "POST execs", "GET execs", "GET execs/*", "GET execs/*/stream",
	"POST execs/*/signal", "PUT files", "GET files", "PATCH settings", "POST controls", "GET access-requests", "POST access-requests/*/answer", "POST extend"}

func init() {
	for _, name := range toKeeper {
		operations[name] = operation{anyQuery: true, do: (*call).live}
	}
	operations["POST stop"] = operation{do: (*call).stop}
}

type operation struct {
	remove bool // it needs the role delete, and every other one the role use
	// mine: of the accesses with the role use only the one of the creator, or else one with the role delete.
	mine  bool
	query []string
	// anyQuery: another part reads the query.
	anyQuery bool
	do       func(*call) error
}

var operations = map[string]operation{
	"GET":                {do: (*call).getRun},
	"GET events":         {query: []string{"after", "limit"}, do: (*call).listEvents},
	"GET events/follow":  {query: []string{"after"}, do: (*call).followEvents},
	"GET blobs/*":        {query: []string{"position"}, do: (*call).getBlob},
	"GET result":         {do: (*call).getResult},
	"GET result/*":       {query: []string{"position"}, do: (*call).getResultPart},
	"POST result/remove": {mine: true, do: (*call).removeResults},
	"GET verify":         {do: (*call).verifyRun},
	"GET export":         {query: []string{"force"}, do: (*call).exportRun},
	"POST remove":        {remove: true, do: (*call).removeRun},
	"GET inputs/*":       {anyQuery: true, do: (*call).getInput},
	"PUT inputs/*":       {anyQuery: true, do: (*call).putInput},
}

// ServeHTTP is part of [http.Handler].
func (a *API) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	c := &call{API: a, w: w, r: r, name: newName()}
	c.patience()
	w.Header().Set("aviary-request-id", c.name)
	w.Header().Set("x-content-type-options", "nosniff")
	w.Header().Set("cache-control", "no-store")
	if err := c.serve(); err != nil {
		c.refused(err)
	}
}

// patience gives the client some time for the next bytes.
func (c *call) patience() {
	_ = http.NewResponseController(c.w).SetWriteDeadline(time.Now().Add(or(c.Slow, slow)))
}

func or(set, usual time.Duration) time.Duration {
	if set > 0 {
		return set
	}
	return usual
}

func (c *call) serve() error {
	pin, ok := session.Caller(c.r)
	if !ok {
		return refuse(run.InvalidAccess, "This connection has no key.", nil)
	}
	c.pin = pin
	accesses, err := c.Directory.Accesses(c.r.Context(), pin)
	if err != nil {
		return refuse(run.Unavailable, "Nobody can tell now what this key may do.", nil)
	}
	if len(accesses) == 0 {
		return refuse(run.InvalidAccess, "This key has no access, or its access is over.", nil)
	}
	parts := strings.Split(strings.TrimPrefix(c.r.URL.EscapedPath(), "/"), "/")
	if parts[0] == "place" && len(parts) == 1 || parts[0] == "runs" && len(parts) == 1 {
		return refuse(run.NotOffered, "The Kubernetes API answers this call on a cluster.", map[string]any{"member": parts[0], "reason": "The core knows no more than the runs of this access."})
	}
	if parts[0] != "runs" || len(parts) < 2 || !record.IsRunID(parts[1]) {
		return refuse(run.NotFound, "There is no such call.", nil)
	}
	c.run = parts[1]
	op, rest := find(c.r.Method, parts[2:])
	may, err := c.look(accesses, op)
	if err != nil {
		return err
	}
	if !may {
		return refuse(run.Forbidden, "This access does not have the role for the call.", nil)
	}
	switch {
	case op.do == nil:
		return refuse(run.NotFound, "There is no such call.", nil)
	case c.known.Removed != nil:
		return refuse(run.RunRemoved, "The records of this run were removed.", nil)
	}
	c.r.SetPathValue("rest", rest)
	if !op.anyQuery {
		if err := c.query(op.query); err != nil {
			return err
		}
	}
	return op.do(c)
}

func find(method string, parts []string) (op operation, rest string) {
	key := method
	if len(parts) > 0 {
		key += " " + strings.Join(parts, "/")
	}
	if op, there := operations[key]; there {
		return op, ""
	}
	if len(parts) > 1 {
		rest = parts[1]
		parts = append([]string{parts[0], "*"}, parts[2:]...)
		key2 := method + " " + strings.Join(parts, "/")
		if op, there := operations[key2]; there {
			return op, rest
		}
		return operation{}, ""
	}
	return operation{}, ""
}

// look finds what the key may do with the run. Whoever may not see it hears the same as for a run that never was.
func (c *call) look(accesses []cluster.Access, op operation) (may bool, err error) {
	unknown := refuse(run.RunNotFound, "There is no such run.", nil)
	var mine []cluster.Access
	for _, a := range accesses {
		if a.Run == c.run {
			mine = append(mine, a)
		}
	}
	if len(mine) == 0 {
		return false, unknown
	}
	if c.known, c.there, err = c.Core.Look(c.r.Context(), c.run); err != nil {
		return false, err
	}
	sees := false
	for _, a := range mine {
		// After the object is gone a run is there for whoever created it and for the readers of the place. The right to
		// remove it needs neither, since the place has asked for it by itself.
		reads := a.Use && (!a.Ended || c.there && (a.Reader || c.created(a)))
		removes := a.Delete && (!a.Ended || c.there && c.known.Removed == nil)
		sees = sees || reads || removes
		if op.remove && removes || op.mine && (removes || reads && c.created(a)) || !op.remove && !op.mine && reads {
			may, c.access = true, a
		}
	}
	if !sees {
		return false, unknown
	}
	return may, nil
}

// still is an error when the access that allowed this call is over or was taken away since.
func (c *call) still() error {
	accesses, err := c.Directory.Accesses(c.r.Context(), c.pin)
	if err != nil {
		return err
	}
	for _, a := range accesses {
		// A client renews its access with a new one of the same kind.
		if a.Run == c.run && a.By == c.access.By && a.Ended == c.access.Ended && a.Reader == c.access.Reader && a.Use == c.access.Use {
			return nil
		}
	}
	return errOver
}

// allowed looks at the access once more, right before the one step that counts. A body may take a minute to arrive, and a
// check waits for its turn.
func (c *call) allowed() error {
	switch err := c.still(); {
	case errors.Is(err, errOver):
		return refuse(run.InvalidAccess, "This key has no access, or its access is over.", nil)
	case err != nil:
		return refuse(run.Unavailable, "Nobody can tell now what this key may do.", nil)
	}
	return nil
}

var errOver = errors.New("runapi: the access is over")

// query refuses what the call does not know, and a name that stands there twice.
func (c *call) query(allowed []string) error {
	values, err := url.ParseQuery(c.r.URL.RawQuery)
	if err != nil {
		return refuse(run.InvalidRequest, "The query cannot be read.", nil)
	}
	for name, given := range values {
		found := false
		for _, one := range allowed {
			found = found || one == name
		}
		if !found || len(given) != 1 {
			return refuse(run.InvalidRequest, "The call does not have such a member in its query, or has it once only.", nil)
		}
	}
	return nil
}

// number reads a whole number from the query.
func (c *call) number(name string, usual, least, most int64) (int64, error) {
	values := c.r.URL.Query()
	if !values.Has(name) {
		return usual, nil
	}
	return whole(name, values.Get(name), least, most)
}

var digits = regexp.MustCompile(`^(0|[1-9][0-9]{0,15})$`)

func whole(name, text string, least, most int64) (int64, error) {
	n, err := strconv.ParseInt(text, 10, 64)
	if !digits.MatchString(text) || err != nil || n < least || n > most {
		return 0, refuse(run.InvalidRequest, "A number of the request is none, or is out of its bounds.", map[string]any{"member": name})
	}
	return n, nil
}

const mostWhole = 1<<53 - 1

func (c *call) reply(value any) error {
	text, err := json.Marshal(value)
	if err != nil {
		return err
	}
	c.w.Header().Set("content-type", "application/json")
	_, _ = c.w.Write(append(text, '\n'))
	return nil
}

// refused writes the one form of an error. A fault of the core goes to its log by the id of the request, and the client
// hears no more than that.
func (c *call) refused(err error) {
	c.patience() // what came before can have used up the time
	e := c.told(err)
	if e.Code == run.InternalError && c.Log != nil && c.r.Context().Err() == nil {
		c.Log.Error("a call was not answered", "request", c.name, "run", c.run, "error", err)
	}
	about := map[string]any{"code": e.Code, "message": e.Message, "request_id": c.name}
	if len(e.Details) > 0 {
		about["details"] = e.Details
	}
	text, err := json.Marshal(map[string]any{"error": about})
	if err != nil {
		text = nil
	}
	for _, name := range []string{"content-disposition", "content-length"} {
		c.w.Header().Del(name)
	}
	if e.Code == run.InvalidAccess {
		// The key keeps no connection.
		c.w.Header().Set("connection", "close")
	}
	c.w.Header().Set("content-type", "application/json")
	c.w.WriteHeader(e.Code.Status())
	_, _ = c.w.Write(append(text, '\n'))
}

func (c *call) told(err error) *run.Error {
	var e *run.Error
	switch {
	case errors.As(err, &e):
		return e
	case errors.Is(err, record.ErrRunLives):
		e = &run.Error{Code: run.WrongState, Message: "The run has not ended."}
	case errors.Is(err, core.ErrOldSender):
		e = &run.Error{Code: run.WrongState, Message: "The log of this run is from before a restore. It can only be read."}
	case errors.Is(err, core.ErrFaulty):
		e = &run.Error{Code: run.LogFaulty, Message: "The log of the run has a fault."}
	case intake.IsCode(err, intake.CodeGone), errors.Is(err, record.ErrNoRun):
		// It went between the look and the call.
		e = &run.Error{Code: run.RunRemoved, Message: "The records of this run were removed."}
	case intake.IsCode(err, intake.CodeBusy):
		e = &run.Error{Code: run.LimitReached, Message: "Too many are at it at one time."}
	case intake.IsCode(err, intake.CodeUnavailable):
		e = &run.Error{Code: run.Unavailable, Message: "The core cannot do it now."}
	default:
		e = &run.Error{Code: run.InternalError, Message: "The core could not answer."}
	}
	return e
}

// newName gives rqs_ and a ULID: the time in milliseconds and 80 bits by chance.
func newName() string {
	const letters = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	var out [26]byte
	at := uint64(time.Now().UnixMilli())
	for i := 9; i >= 0; i-- {
		out[i], at = letters[at&31], at>>5
	}
	_, _ = rand.Read(out[10:])
	for i := 10; i < len(out); i++ {
		out[i] = letters[out[i]&31]
	}
	return "rqs_" + string(out[:])
}

// body reads the one JSON object of a request.
func (c *call) body() (record.Value, error) {
	control := http.NewResponseController(c.w)
	_ = control.SetReadDeadline(time.Now().Add(or(c.Slow, slow)))
	text, err := io.ReadAll(http.MaxBytesReader(c.w, c.r.Body, maxBody))
	if err == nil {
		// Only now: the server itself reads what is left of a body before it sends the answer, and would wait for ever.
		_ = control.SetReadDeadline(time.Time{})
	}
	var large *http.MaxBytesError
	switch {
	case errors.As(err, &large):
		return record.Value{}, refuse(run.TooLarge, "The body is too large.", map[string]any{"bytes": maxBody})
	case err != nil:
		return record.Value{}, refuse(run.InvalidRequest, "The body did not arrive whole.", nil)
	}
	value, err := record.Parse(text, maxBody)
	if err != nil || value.Kind() != record.Object {
		return record.Value{}, refuse(run.InvalidRequest, "The body is not one JSON object in the form of the contract.", nil)
	}
	return value, nil
}
