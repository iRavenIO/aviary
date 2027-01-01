package anthropic

import (
	"strings"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Schema is the id of the request schema whose traffic this package decodes.
// av-proxy feeds the decoder only an exchange whose rule names this schema
// and that Matches.
const Schema = "anthropic-messages"

// Adapter is the decoder as av-proxy's dispatch sees it. It reads the
// Anthropic request headers itself, so the proxy knows none of them.
type Adapter struct {
	D *Decoder
}

// NewAdapter returns the adapter of a new run decoder.
func NewAdapter(emit func(wire.Event)) Adapter { return Adapter{D: New(emit)} }

// Matches reports whether an exchange is a Messages call.
func (Adapter) Matches(host, method, path string) bool { return Matches(host, method, path) }

// MaxRequestBytes is the most of a request body the decoder takes.
func (Adapter) MaxRequestBytes() int { return MaxRequestBytes }

// MaxResponseBytes is the most of an answer the decoder takes.
func (Adapter) MaxResponseBytes() int { return MaxResponseBytes }

// Start starts a call from the request head: the declared body length (-1
// when unknown), whether the body has a content-encoding, and the header
// fields with lower-case names.
func (a Adapter) Start(contentLength int64, coding string, encoded bool, h httpcanon.Header, at time.Time) *Call {
	return a.D.Begin(infoOf(contentLength, coding, encoded, h), at)
}

func infoOf(contentLength int64, coding string, encoded bool, h httpcanon.Header) Info {
	return Info{
		ContentLength: contentLength, Coding: coding, Encoded: encoded,
		Beta:         strings.Join(h.Values("anthropic-beta"), ","),
		RequestClass: RequestClassOf(h.Values(RequestClassHeader)),
	}
}
