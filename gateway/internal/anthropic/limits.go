// Package anthropic is the adapter that turns the traffic of the Anthropic
// Messages API into trace events (ruling E19, docs/trace-contract.md). It is
// fed by the tee of av-proxy with the bytes of one request and its answer.
//
// Every byte is untrusted: the request comes from the guest, the answer from
// the network. The package reads JSON with a bounded, strict, one-pass lexer
// and builds no tree. It never guesses: what it does not recognise gives one
// "unrecognized" note and no event.
package anthropic

// Bounds. They are named constants in the manner of ruling G17.
const (
	// MaxRequestBytes is the most of a request body the decoder takes.
	MaxRequestBytes = 8 << 20
	// MaxResponseBytes is the most of an answer the decoder takes.
	MaxResponseBytes = 16 << 20
	// MaxLineBytes is the longest server-sent line.
	MaxLineBytes = 1 << 20
	// MaxEventText is the text of one event; more is cut.
	MaxEventText = 64 << 10
	// MaxThreads is the number of conversations tracked per run. A new one
	// over it replaces the least recently used side thread, else the least
	// recently used thread.
	MaxThreads = 64
	// MaxChainHashes is the size of the set of message chain hashes per run.
	// When it is full the decoder stops and says so once: a hash set that
	// forgets would write old messages again.
	MaxChainHashes = 50000
	// MaxOpenToolCalls is the number of tool calls without a result.
	MaxOpenToolCalls = 10000
	// MaxDepth is the deepest JSON nesting.
	MaxDepth = 64
	// MaxObjectKeys is the most keys one JSON object may have.
	MaxObjectKeys = 10000
	// MaxKeyBytes is the longest object key kept.
	MaxKeyBytes = 256
	// MaxOpenBlocks is the number of content blocks of one answer that may
	// be open at once.
	MaxOpenBlocks = 16
	// MaxBlockBytes is the most text or tool input of one block the decoder
	// holds. A block over it is still shown (cut) but is not hashed.
	MaxBlockBytes = 8 << 20
	// MaxEventsPerExchange bounds the events one request and its answer give.
	MaxEventsPerExchange = 20000
	// BudgetBytes bounds the bytes all open exchanges of a run hold in the
	// decoder at once.
	BudgetBytes = 64 << 20
	// MaxErrorBody is the most of a non-2xx answer that is read.
	MaxErrorBody = 1 << 20

	// ContextWindow is the window size for a request without the long
	// window beta (ruling E24).
	ContextWindow = 200000
	// ContextWindowLong is the window size when the request names the
	// long window.
	ContextWindowLong = 1000000
)

// Host, Method and Path are what the decoder keys on (ruling E19).
const (
	Host   = "api.anthropic.com"
	Method = "POST"
	Path   = "/v1/messages"
)

// Matches reports whether an exchange is a Messages call. A query string on
// the path is allowed; /v1/messages/count_tokens is not decoded.
func Matches(host, method, path string) bool {
	if i := indexByte(path, '?'); i >= 0 {
		path = path[:i]
	}
	return host == Host && method == Method && path == Path
}

func indexByte(s string, c byte) int {
	for i := 0; i < len(s); i++ {
		if s[i] == c {
			return i
		}
	}
	return -1
}
