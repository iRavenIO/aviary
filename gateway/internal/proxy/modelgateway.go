package proxy

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// The fields that a model gateway reads beside the call. All that begin with gatewayFields are this gateway's to write: with them a
// caller names a run, a ceiling, another model or another person.
const (
	gatewayFields  = "odin-"
	gatewayRun     = "odin-tag-run"
	gatewayCeiling = "odin-run-ceiling"

	// mostRefusal is as much of a refusal as is read for its reason.
	mostRefusal = 64 << 10
)

var gatewayWord = regexp.MustCompile(`^[a-z][a-z_]{0,31}$`)

// nameRun says in a call to a model gateway which run it is for. Nothing that the box wrote in these fields goes on.
func (ex *exchange) nameRun() {
	g, req := ex.d.ModelGateway, ex.req
	if g == nil {
		return
	}
	req.Header = slices.DeleteFunc(slices.Clone(req.Header), func(f httpcanon.Field) bool { return strings.HasPrefix(strings.ToLower(f.Name), gatewayFields) })
	req.Header = append(req.Header, httpcanon.Field{Name: gatewayRun, Value: g.Run})
	if g.Ceiling > 0 {
		req.Header = append(req.Header, httpcanon.Field{Name: gatewayCeiling, Value: strconv.FormatInt(g.Ceiling, 10)})
	}
}

// ceilingReached reads the refusal of a model gateway. One because of a ceiling has its reason in the record of the call, and the
// run is told of the first.
func (ex *exchange) ceilingReached(resp *httpcanon.Response) {
	if ex.d.ModelGateway == nil || resp.StatusCode != http.StatusTooManyRequests {
		return
	}
	text, err := io.ReadAll(io.LimitReader(resp.Body, mostRefusal))
	rest := resp.Body
	resp.Body = io.MultiReader(bytes.NewReader(text), rest)
	if err != nil {
		resp.Body = io.MultiReader(bytes.NewReader(text), failing{err})
		return
	}
	var said struct {
		Error struct {
			Details struct {
				SubjectKind string `json:"subject_kind"`
			} `json:"details"`
		} `json:"error"`
	}
	// Each form of the API has its own place for the word.
	if !bytes.Contains(text, []byte(`"ceiling_reached"`)) || json.Unmarshal(text, &said) != nil {
		return
	}
	of := said.Error.Details.SubjectKind
	if !gatewayWord.MatchString(of) {
		of = ""
	}
	ex.rec.Reason = "the model gateway refused the call: a ceiling of cost is reached"
	if of != "" {
		ex.rec.Reason += " (" + of + ")"
	}
	ex.st.s.calls.ceiling.Do(func() { ex.st.s.record(wire.ModelGatewayCeiling{Of: of}) })
}

type failing struct{ err error }

func (f failing) Read([]byte) (int, error) { return 0, f.err }
