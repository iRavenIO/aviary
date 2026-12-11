// Package openai is the adapter that turns the traffic of the OpenAI
// Responses API into trace events (premium plan, phase F, section 1.6;
// docs/trace-contract.md). It is fed by the tee of av-proxy with the bytes of
// one request and its answer.
//
// Every byte is untrusted: the request comes from the guest, the answer from
// the network. The package reads JSON with the bounded, strict, one-pass lexer
// of streamread and builds no tree. It never guesses: what it does not
// recognise gives one "unrecognized" note and no event. Encrypted reasoning is
// skipped by the lexer and never held, hashed or written.
package openai

// Schema is the id of the request schema whose traffic this package decodes.
// av-proxy feeds the decoder only an exchange whose rule names this schema
// and that Matches.
const Schema = "openai-responses"

// Bounds. They are named constants in the manner of ruling G17, copied from
// the Anthropic adapter unless a line says otherwise.
const (
	// MaxRequestBytes is the most of a request body the decoder takes. It is
	// the request limit of the openai-responses rule (plan section 1.5):
	// Codex sends the whole conversation in each request.
	MaxRequestBytes = 32 << 20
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
	// MaxChainHashes is the size of the set of item chain hashes per run.
	// When it is full the decoder gives up the oldest other thread, and says
	// so once.
	MaxChainHashes = 50000
	// MaxOpenToolCalls is the number of tool calls without a result.
	MaxOpenToolCalls = 10000
	// MaxDepth is the deepest JSON nesting.
	MaxDepth = 64
	// MaxObjectKeys is the most keys one JSON object may have.
	MaxObjectKeys = 10000
	// MaxKeyBytes is the longest object key kept.
	MaxKeyBytes = 256
	// MaxOpenParts is the number of text parts of one answer that may be open
	// at once (the Anthropic adapter's MaxOpenBlocks).
	MaxOpenParts = 16
	// MaxEventsPerExchange bounds the events one request and its answer give.
	MaxEventsPerExchange = 20000
	// MaxStreamEvents bounds the server-sent events of one answer that are
	// read, whether or not they give a trace event.
	MaxStreamEvents = 200000
	// BudgetBytes bounds the bytes all open exchanges of a run hold in the
	// decoder at once.
	BudgetBytes = 64 << 20
	// MaxErrorBody is the most of a non-2xx answer that is read.
	MaxErrorBody = 1 << 20
)

// Host, Method and Path are what the decoder keys on (plan section 1.5).
const (
	Host   = "api.openai.com"
	Method = "POST"
	Path   = "/v1/responses"
)

// ChatGPTSchema is the id of the request schema of Codex signed in with a
// ChatGPT subscription (spike SF-1). Its bodies are Responses API bodies, so
// this package decodes them too; only the host and the base path differ.
const ChatGPTSchema = "openai-chatgpt"

// ChatGPTHost, ChatGPTMethod and ChatGPTPath are the one endpoint of the
// ChatGPT sign-in that is decoded: the Responses call under
// chatgpt.com/backend-api/codex (spike SF-1).
const (
	ChatGPTHost   = "chatgpt.com"
	ChatGPTMethod = "POST"
	ChatGPTPath   = "/backend-api/codex/responses"
)

// Matches reports whether an exchange is a Responses call. A query string on
// the path is allowed; /v1/responses/compact and /v1/responses/{id} are not
// decoded.
func Matches(host, method, path string) bool {
	return host == Host && method == Method && withoutQuery(path) == Path
}

// MatchesChatGPT reports whether an exchange is a Responses call of the
// ChatGPT sign-in. As with Matches, a query string is allowed and no other
// path under the base is decoded.
func MatchesChatGPT(host, method, path string) bool {
	return host == ChatGPTHost && method == ChatGPTMethod && withoutQuery(path) == ChatGPTPath
}

func withoutQuery(path string) string {
	for i := 0; i < len(path); i++ {
		if path[i] == '?' {
			return path[:i]
		}
	}
	return path
}
