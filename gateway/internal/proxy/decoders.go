package proxy

import (
	"sort"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/anthropic"
	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/openai"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// decoder turns the traffic of one model API into trace events. The tee
// holds one per schema id for the run; its state is the run's.
type decoder interface {
	// Matches reports whether an exchange is a call the decoder reads.
	Matches(host, method, path string) bool
	// Begin starts a call. It runs in the drain goroutine.
	Begin(info decodeInfo, at time.Time) decodeCall
	// MaxRequestBytes and MaxResponseBytes are the most of a body the
	// decoder takes; the tee feeds one byte more so the decoder sees the
	// overrun.
	MaxRequestBytes() int
	MaxResponseBytes() int
}

// decodeInfo is the request head a decoder starts from. Header is a copy:
// Begin reads it in the drain goroutine, after the traffic moved on.
type decodeInfo struct {
	// ContentLength is the declared length of the body, or -1.
	ContentLength int64
	// Coding is the content-encoding of the body that the decoder opens, or "".
	Coding string
	// Encoded is true when the body has a content-encoding that is not opened.
	Encoded bool
	// Header holds the request's header fields with lower-case names.
	Header httpcanon.Header
	// Fold is what the fold did to the forwarded body; the decoder reads
	// the original body.
	Fold anthropic.Fold
}

// decodeCall is one request and its answer, fed by the drain goroutine.
type decodeCall interface {
	RequestData(p []byte, at time.Time)
	RequestEnd(complete bool, at time.Time)
	Gap(request bool, at time.Time)
	ResponseHead(status int, contentType string, encoded bool, at time.Time)
	ResponseData(p []byte, at time.Time)
	ResponseEnd(complete bool, at time.Time)
	Close()
}

// decoderMakers is the registry: a schema id of a rule and the decoder of a
// run for it. A schema without an entry is never decoded.
var decoderMakers = map[string]func(emit func(wire.Event)) decoder{
	anthropic.Schema: func(emit func(wire.Event)) decoder { return anthropicDecoder{anthropic.NewAdapter(emit)} },
	openai.Schema:    func(emit func(wire.Event)) decoder { return openaiDecoder{openai.NewAdapter(emit)} },
	// The ChatGPT sign-in of Codex sends Responses API bodies to its own
	// host and path: the same decoder, its own endpoint.
	openai.ChatGPTSchema: func(emit func(wire.Event)) decoder { return chatgptDecoder{openaiDecoder{openai.NewAdapter(emit)}} },
}

// modelPaths are the paths on which a model answers, by the host of its provider. A count of tokens is not one. They count
// whatever rule let the request pass, so a rule of the person's own does not lift the limit.
var modelPaths = map[string][]string{
	anthropic.Host:     {anthropic.Path, "/v1/messages/batches", "/v1/complete"},
	openai.Host:        {openai.Path, "/v1/chat/completions", "/v1/completions", "/v1/batches"},
	openai.ChatGPTHost: {openai.ChatGPTPath},
}

// decoderSet is the decoders of one run, keyed by schema id.
type decoderSet map[string]decoder

func newDecoderSet(emit func(wire.Event)) decoderSet {
	set := make(decoderSet, len(decoderMakers))
	for id, mk := range decoderMakers {
		set[id] = mk(emit)
	}
	return set
}

// pick returns the decoder of an exchange, or nil. A rule with a schema id
// is decoded only when the id names a decoder and that decoder matches the
// exchange: an unknown schema, or one provider's schema on another's host,
// is not decoded. A rule without a schema id falls back to the decoder that
// matches, as before: the decoder only
// observes, and a person who replaced the built-in rule keeps the trace.
// path is canonical. Its encoded slashes count as separators here: the server
// may read them so, and a model call must not leave the trace by spelling.
func (s decoderSet) pick(schema, host, method, path string) decoder {
	path = strings.ReplaceAll(path, "%2F", "/")
	if schema == "" {
		// Matches of the registered decoders are disjoint (one host each),
		// so at most one can match; the sorted order makes it fixed anyway.
		ids := make([]string, 0, len(s))
		for id := range s {
			ids = append(ids, id)
		}
		sort.Strings(ids)
		for _, id := range ids {
			if d := s[id]; d.Matches(host, method, path) {
				return d
			}
		}
		return nil
	}
	d := s[schema]
	if d == nil || !d.Matches(host, method, path) {
		return nil
	}
	return d
}

// anthropicDecoder fits the Anthropic adapter to the interface.
type anthropicDecoder struct{ anthropic.Adapter }

func (a anthropicDecoder) Begin(info decodeInfo, at time.Time) decodeCall {
	return a.StartFolded(info.ContentLength, info.Coding, info.Encoded, info.Header, info.Fold, at)
}

// openaiDecoder fits the Responses adapter to the interface. It passes no
// request header: the Responses decoder reads none.
type openaiDecoder struct{ openai.Adapter }

func (a openaiDecoder) Begin(info decodeInfo, at time.Time) decodeCall {
	return a.Start(info.ContentLength, info.Coding, info.Encoded, at)
}

// chatgptDecoder is the Responses decoder on the endpoint of the ChatGPT
// sign-in. It matches only chatgpt.com/backend-api/codex/responses, so the
// schema of the one sign-in never decodes the other's endpoint.
type chatgptDecoder struct{ openaiDecoder }

func (chatgptDecoder) Matches(host, method, path string) bool {
	return openai.MatchesChatGPT(host, method, path)
}
