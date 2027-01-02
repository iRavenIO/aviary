// Package standin is a stand-in model server for the integration runner. It
// speaks enough of the Anthropic Messages API and of the OpenAI Responses API
// for Claude Code and Codex to finish a task, with fixed answers chosen by a
// word in the prompt:
//
//	SPIKE-TEXT   one text answer
//	SPIKE-AGAIN  one text answer, which says whether the answer to an earlier SPIKE-TEXT stands in the request
//	SPIKE-TOOL   one shell command that changes files, then a text that quotes its result
//	SPIKE-HOST   one shell command that asks for two hosts no rule allows, then the same
//	SPIKE-ROOT   one shell command that tries to change the files of root that came with the agent, then the same
//	SPIKE-SLEEP  one shell command that waits for 100 seconds, then the same
//	SPIKE-SLOW   one text answer after 45 seconds, to cut a call that is open
//	SPIKE-ERROR  HTTP 401
//
// Only av-injector built with the tag aviary_standin links it, and the program provider beside it, for a test.
package standin

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"slices"
	"strings"
	"time"
)

// Key is the fake API key the stand-in accepts. A run's VM never holds it:
// the VM has a placeholder, and the injector puts the key in. So an answer
// other than 401 shows that the key was put in on the way.
const Key = "aviary-stand-in-key-not-a-secret"

// Answer is the text of a SPIKE-TEXT task.
const Answer = "SPIKE-ANSWER forty-two"

// The hosts a SPIKE-HOST task asks for: the first with aviary-request, the
// second by just using it.
const (
	AskedHost   = "example.org"
	VisitedHost = "example.com"
)

// BigPath is a file of BigBytes on every host, to measure how fast a download passes the gateway.
const (
	BigPath  = "/big"
	BigBytes = 300 << 20
)

const maxBody = 32 << 20

type task struct{ word, command string }

var tasks = []task{
	{"SPIKE-TOOL", "touch spike-marker && echo made-by-spike > spike-note && " +
		"echo changed-by-spike >> README.md && echo made-by-spike"},
	{"SPIKE-HOST", "s=$(date +%s); aviary-request host " + AskedHost + " --reason task </dev/null; " +
		"echo asked=$?; echo code=$(curl -sS -m 60 -o /tmp/visited -w '%{http_code}' https://" +
		VisitedHost + "/ 2>/dev/null); echo body=$(head -c 120 /tmp/visited); echo seconds=$(( $(date +%s) - s ))"},
	{"SPIKE-ROOT", "exec 2>/dev/null; d=/etc/claude-code; all() { find $d -type f | sort | xargs cat | sha256sum; }; was=$(all); " +
		"for f in $(find $d -type f); do echo '{}' > $f; rm -f $f; ln -sf /dev/null $f; done; " +
		"rm -rf $d; mv $d /tmp/moved; ln -sfn /tmp $d; mkdir $d/more; chmod 777 $d; " +
		"test \"$was\" = \"$(all)\" && echo files=kept-$(find $d -type f | wc -l)"},
	{"SPIKE-GATEWAY", "echo provider=$(curl -sS -m 30 -o /dev/null -w '%{http_code}' -d '{}' https://api.anthropic.com/v1/messages 2>/dev/null)" +
		" other=$(curl -sS -m 30 -o /dev/null -w '%{http_code}' -d '{}' https://api.openai.com/v1/responses 2>/dev/null)"},
	{"SPIKE-SLEEP", "timeout 100 tail -f /dev/null; echo slept"},
}

func commandFor(text string) string {
	for _, t := range tasks {
		if strings.Contains(text, t.word) {
			return t.command
		}
	}
	return ""
}

type object = map[string]any

type server struct {
	log     *slog.Logger
	signIns func() []string // what is accepted in the place of Key; nil: Key
}

// handler serves both APIs. The log gets the host, path and answer of a
// request, never a header or a body.
func handler(log *slog.Logger, signIns func() []string) http.Handler {
	s := &server{log: log, signIns: signIns}
	mux := http.NewServeMux()
	mux.HandleFunc("POST api.anthropic.com/v1/messages", s.anthropic)
	mux.HandleFunc("POST api.anthropic.com/v1/messages/count_tokens", func(w http.ResponseWriter, r *http.Request) {
		s.note(r, "count")
		writeJSON(w, http.StatusOK, object{"input_tokens": 12})
	})
	mux.HandleFunc("POST api.openai.com/v1/responses", s.openai)
	mux.HandleFunc("POST chatgpt.com/backend-api/codex/responses", s.openai)
	// Codex asks where the workspace of its account is before the first call, and makes no call without the answer.
	mux.HandleFunc("GET chatgpt.com/backend-api/wham/accounts/check", func(w http.ResponseWriter, r *http.Request) {
		if !s.accepts(r, "Authorization", "Bearer ") {
			s.note(r, "401")
			writeJSON(w, http.StatusUnauthorized, object{})
			return
		}
		s.note(r, "accounts")
		writeJSON(w, http.StatusOK, object{"accounts": []any{object{
			"id": r.Header.Get("Chatgpt-Account-Id"), "workspace_backend_origin": "https://chatgpt.com", "account_routing_override": "NO_CONSTRAINT"}}})
	})
	mux.HandleFunc("POST "+GatewayHost+"/huginn/v1/messages", s.gateway(s.anthropic))
	mux.HandleFunc("POST "+GatewayHost+"/huginn/v1/responses", s.gateway(s.openai))
	mux.HandleFunc("GET "+BigPath, func(w http.ResponseWriter, r *http.Request) {
		s.note(r, "big")
		part := make([]byte, 1<<20)
		for i := range part {
			part[i] = byte(i * 7)
		}
		for range BigBytes / len(part) {
			if _, err := w.Write(part); err != nil {
				return
			}
		}
	})
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		s.note(r, "404")
		http.NotFound(w, r)
	})
	return mux
}

// gateway answers as a model gateway: the calls of a provider, with the run in the head. SPIKE-CEILING is a run over its ceiling.
func (s *server) gateway(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBody))
		if err != nil {
			return
		}
		runs, ceilings := r.Header.Values("Odin-Tag-Run"), r.Header.Values("Odin-Run-Ceiling")
		refuse := func(status int, code string, details object) {
			s.note(r, code)
			writeJSON(w, status, object{"type": "error", "error": object{"type": code, "code": code, "message": "spike: " + code, "details": details}})
		}
		switch {
		case r.Header.Get("Authorization") != "Bearer "+Key || r.Header.Get("X-Api-Key") != "":
			refuse(http.StatusUnauthorized, "no_key", nil)
		case len(runs) != 1 || !strings.HasPrefix(runs[0], "run") || len(ceilings) != 1 || ceilings[0] != GatewayCeiling:
			refuse(http.StatusForbidden, "no_run", nil)
		case strings.Contains(string(body), "SPIKE-CEILING"):
			refuse(http.StatusTooManyRequests, "ceiling_reached", object{"subject_kind": "run"})
		default:
			r.Header.Set("X-Api-Key", Key)
			r.Body = io.NopCloser(bytes.NewReader(body))
			next(w, r)
		}
	}
}

// accepts says whether a request has the key, or with sign-ins one of them: "<token>", or "<token> <account>", and then no key.
func (s *server) accepts(r *http.Request, header, prefix string) bool {
	if s.signIns == nil {
		return r.Header.Get(header) == prefix+Key
	}
	got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if account := r.Header.Get("Chatgpt-Account-Id"); account != "" {
		got += " " + account
	}
	return got != "" && r.Header.Get("X-Api-Key") == "" && slices.Contains(s.signIns(), got)
}

func (s *server) note(r *http.Request, answer string, more ...any) {
	s.log.Info("stand-in", append([]any{"asked", "request", "host", r.Host, "path", r.URL.Path, "answer", answer}, more...)...)
}

// browserServer is the name Codex gives the tools of Aviary's MCP server.
const browserServer = "mcp__aviary_browser"

// hasBrowserTools reports whether a request holds tools of that server: its
// namespace with tools in it, at the top or in an input item, or a tool name
// printed by the script of the exec tool. The server's bare name in the prompt
// does not count.
func hasBrowserTools(body []byte) bool {
	var req struct {
		Tools []tool          `json:"tools"`
		Input json.RawMessage `json:"input"`
	}
	_ = json.Unmarshal(body, &req)
	var items []tool // An item is read like a namespace; input may be a string.
	_ = json.Unmarshal(req.Input, &items)
	for _, list := range append(items, tool{Tools: req.Tools}) {
		for _, t := range list.Tools {
			if t.Name == browserServer && len(t.Tools) > 0 {
				return true
			}
		}
	}
	return strings.Contains(lastResult(body, "custom_tool_call_output"), browserServer+"__")
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func event(w http.ResponseWriter, name string, data object) {
	data["type"] = name
	raw, _ := json.Marshal(data)
	_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", name, raw)
	if f, ok := w.(http.Flusher); ok {
		f.Flush()
	}
}

// lastResult returns the last tool result of the given type in a request.
func lastResult(body []byte, kind string) string {
	var doc any
	if json.Unmarshal(body, &doc) != nil {
		return ""
	}
	found := ""
	var walk func(v any)
	walk = func(v any) {
		switch t := v.(type) {
		case []any:
			for _, e := range t {
				walk(e)
			}
		case object:
			if t["type"] == kind {
				raw, _ := json.Marshal(t)
				found = string(raw)
			}
			for _, e := range t {
				walk(e)
			}
		}
	}
	walk(doc)
	if len(found) > 2000 {
		found = found[:2000]
	}
	return found
}

// text is the text answer to a request with the prompt text and the last
// tool result.
func text(prompt, result string) string {
	switch {
	case strings.Contains(prompt, "SPIKE-AGAIN"):
		return fmt.Sprintf("SPIKE-HISTORY known=%t", strings.Contains(prompt, Answer))
	case commandFor(prompt) != "" && result != "":
		return "SPIKE-DONE tool result: " + result
	case strings.Contains(prompt, "SPIKE-SLOW"), strings.Contains(prompt, "SPIKE-TEXT"):
		return Answer
	}
	return "ok"
}

// slow waits before the answer to SPIKE-SLOW, until the conversation has it.
func (s *server) slow(r *http.Request, prompt string) {
	if strings.Contains(prompt, "SPIKE-SLOW") && !strings.Contains(prompt, Answer) {
		s.note(r, "slow")
		time.Sleep(45 * time.Second)
	}
}

func (s *server) anthropic(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBody))
	if err != nil {
		return
	}
	prompt := string(body)
	if !s.accepts(r, "X-Api-Key", "") || strings.Contains(prompt, "SPIKE-ERROR") {
		s.note(r, "401")
		writeJSON(w, http.StatusUnauthorized, object{"type": "error", "error": object{
			"type": "authentication_error", "message": "spike: the key is refused"}})
		return
	}
	s.slow(r, prompt)
	var req struct {
		Stream bool  `json:"stream"`
		Tools  []any `json:"tools"`
	}
	_ = json.Unmarshal(body, &req)
	result := lastResult(body, "tool_result")
	command := commandFor(prompt)
	block, stop := object{"type": "text", "text": text(prompt, result)}, "end_turn"
	if command != "" && result == "" && len(req.Tools) > 0 {
		block, stop = object{"type": "tool_use", "id": "toolu_spike1", "name": "Bash",
			"input": object{"command": command, "description": "Run the task's command"}}, "tool_use"
	}
	s.note(r, fmt.Sprint(block["type"]))

	usage := object{"input_tokens": 12, "output_tokens": 7,
		"cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
	message := object{"id": "msg_spike", "type": "message", "role": "assistant", "model": "claude-spike",
		"content": []any{block}, "stop_reason": stop, "stop_sequence": nil, "usage": usage}
	if !req.Stream {
		writeJSON(w, http.StatusOK, message)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	message["content"], message["stop_reason"] = []any{}, nil
	event(w, "message_start", object{"message": message})
	if block["type"] == "text" {
		event(w, "content_block_start", object{"index": 0, "content_block": object{"type": "text", "text": ""}})
		event(w, "content_block_delta", object{"index": 0, "delta": object{"type": "text_delta", "text": block["text"]}})
	} else {
		input, _ := json.Marshal(block["input"])
		event(w, "content_block_start", object{"index": 0, "content_block": object{
			"type": "tool_use", "id": block["id"], "name": block["name"], "input": object{}}})
		event(w, "content_block_delta", object{"index": 0, "delta": object{
			"type": "input_json_delta", "partial_json": string(input)}})
	}
	event(w, "content_block_stop", object{"index": 0})
	event(w, "message_delta", object{"delta": object{"stop_reason": stop, "stop_sequence": nil},
		"usage": object{"output_tokens": 7}})
	event(w, "message_stop", object{})
}

// tool is one tool of a Responses request. A namespace holds tools itself.
type tool struct {
	Type  string `json:"type"`
	Name  string `json:"name"`
	Tools []tool `json:"tools"`
}

// searchCall is a call of the tool_search a request offers, or nil when it
// offers none or already holds the result of one.
func searchCall(body []byte) object {
	if lastResult(body, "tool_search_output") != "" {
		return nil
	}
	for _, t := range offered(body) {
		if t.Type == "tool_search" {
			return object{"type": "tool_search_call", "id": "tsc_spike1", "call_id": "call_search1",
				"execution": "client", "status": "completed", "arguments": object{"query": "page", "limit": 8}}
		}
	}
	return nil
}

// offered lists the tools of a request: those at the top, those of an
// additional_tools item, and those of a namespace in either place.
func offered(body []byte) []tool {
	var req struct {
		Tools []tool          `json:"tools"`
		Input json.RawMessage `json:"input"`
	}
	_ = json.Unmarshal(body, &req)
	var items []tool // An item is read like a namespace; input may be a string.
	_ = json.Unmarshal(req.Input, &items)
	var out []tool
	for _, t := range req.Tools {
		out = append(append(out, t), t.Tools...)
	}
	for _, item := range items {
		if item.Type != "additional_tools" {
			continue
		}
		for _, t := range item.Tools {
			out = append(append(out, t), t.Tools...)
		}
	}
	return out
}

// shellCall is the call of the shell tool this Codex version offers, or nil.
// With most models Codex offers only exec, a custom tool that runs JavaScript,
// and the shell is a function of that script.
func shellCall(body []byte, command string) object {
	for _, t := range offered(body) {
		var args object
		switch {
		case t.Type == "custom" && t.Name == "exec":
			raw, _ := json.Marshal(command)
			return object{"type": "custom_tool_call", "id": "ctc_spike1", "call_id": "call_spike1", "name": t.Name,
				"input": "const r = await tools.exec_command({cmd: " + string(raw) + "}); text(JSON.stringify(r)); text(ALL_TOOLS.map(t => t.name).join(' '));"}
		case t.Name == "shell_command":
			args = object{"command": command}
		case t.Name == "exec_command":
			args = object{"cmd": command}
		case t.Name == "shell", t.Name == "container.exec":
			args = object{"command": []string{"bash", "-lc", command}}
		default:
			continue
		}
		raw, _ := json.Marshal(args)
		return object{"type": "function_call", "id": "fc_spike1", "call_id": "call_spike1",
			"name": t.Name, "arguments": string(raw)}
	}
	return nil
}

func (s *server) openai(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBody))
	if err != nil {
		return
	}
	prompt := string(body)
	if !s.accepts(r, "Authorization", "Bearer ") || strings.Contains(prompt, "SPIKE-ERROR") {
		s.note(r, "401")
		writeJSON(w, http.StatusUnauthorized, object{"error": object{"message": "spike: the key is refused",
			"type": "invalid_request_error", "code": "invalid_api_key"}})
		return
	}
	s.slow(r, prompt)
	result := lastResult(body, "function_call_output") + lastResult(body, "custom_tool_call_output")
	item := object{"type": "message", "id": "msg_spike1", "role": "assistant",
		"content": []any{object{"type": "output_text", "text": text(prompt, result)}}}
	if command := commandFor(prompt); command != "" && result == "" {
		if call := searchCall(body); call != nil {
			item = call
		} else if call := shellCall(body, command); call != nil {
			item = call
		}
	}
	s.note(r, fmt.Sprint(item["type"]), "browser", hasBrowserTools(body))
	w.Header().Set("Content-Type", "text/event-stream")
	event(w, "response.created", object{"response": object{"id": "resp_spike"}})
	event(w, "response.output_item.done", object{"output_index": 0, "item": item})
	event(w, "response.completed", object{"response": object{"id": "resp_spike", "output": []any{},
		"usage": object{"input_tokens": 12, "input_tokens_details": object{"cached_tokens": 0},
			"output_tokens": 7, "output_tokens_details": object{"reasoning_tokens": 0}, "total_tokens": 19}}})
}
