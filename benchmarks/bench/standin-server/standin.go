// A stand-in model server. It speaks enough of the Anthropic Messages API and of the
// OpenAI Responses API for Claude Code and Codex to finish a task, with fixed answers chosen by
// a word in the prompt. It listens on the loopback address only and logs each request without
// any header value.
//
//	SPIKE-TEXT   one text answer
//	SPIKE-TOOL   one shell command (touch spike-marker), then a text answer that quotes its result
//	SPIKE-ERROR  HTTP 401
//
// Usage: standin <port> <log file>
package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync"
)

var (
	logMu   sync.Mutex
	logFile *os.File
)

const shellCommand = "touch spike-marker && echo made-by-spike"

func logRequest(r *http.Request, body []byte, note string) {
	names := make([]string, 0, len(r.Header))
	for name := range r.Header {
		names = append(names, name)
	}
	sort.Strings(names)
	var parsed any
	_ = json.Unmarshal(body, &parsed)
	line, _ := json.Marshal(map[string]any{
		"method": r.Method, "path": r.URL.Path, "headers": names, "note": note, "body": parsed,
	})
	logMu.Lock()
	defer logMu.Unlock()
	fmt.Fprintln(logFile, string(line))
}

func sse(w http.ResponseWriter, event string, data any) {
	raw, _ := json.Marshal(data)
	fmt.Fprintf(w, "event: %s\ndata: %s\n\n", event, raw)
	if f, ok := w.(http.Flusher); ok {
		f.Flush()
	}
}

type obj = map[string]any

// lastToolResult returns the text of a tool result in the request, or "" when there is none.
func lastToolResult(body []byte, kind string) string {
	var doc obj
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
		case obj:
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
	if len(found) > 400 {
		found = found[:400]
	}
	return found
}

func anthropic(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	text := string(body)
	var req struct {
		Stream bool  `json:"stream"`
		Tools  []any `json:"tools"`
	}
	_ = json.Unmarshal(body, &req)

	if strings.Contains(text, "SPIKE-ERROR") {
		logRequest(r, body, "401")
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(401)
		fmt.Fprint(w, `{"type":"error","error":{"type":"authentication_error","message":"spike: the key is refused"}}`)
		return
	}

	var block obj
	stop := "end_turn"
	result := lastToolResult(body, "tool_result")
	switch {
	case strings.Contains(text, "SPIKE-TOOL") && len(req.Tools) > 0 && result == "":
		block = obj{"type": "tool_use", "id": "toolu_spike1", "name": "Bash",
			"input": obj{"command": shellCommand, "description": "Make the marker file"}}
		stop = "tool_use"
	case strings.Contains(text, "SPIKE-TOOL") && result != "":
		block = obj{"type": "text", "text": "SPIKE-DONE tool result: " + result}
	case strings.Contains(text, "SPIKE-TEXT"):
		block = obj{"type": "text", "text": "SPIKE-ANSWER forty-two"}
	default:
		block = obj{"type": "text", "text": "ok"}
	}
	logRequest(r, body, fmt.Sprint("answer ", block["type"]))

	usage := obj{"input_tokens": 12, "output_tokens": 7, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
	message := obj{"id": "msg_spike", "type": "message", "role": "assistant", "model": "claude-spike",
		"content": []any{block}, "stop_reason": stop, "stop_sequence": nil, "usage": usage}
	if !req.Stream {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(message)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	start := obj{"id": "msg_spike", "type": "message", "role": "assistant", "model": "claude-spike",
		"content": []any{}, "stop_reason": nil, "stop_sequence": nil, "usage": usage}
	sse(w, "message_start", obj{"type": "message_start", "message": start})
	if block["type"] == "text" {
		sse(w, "content_block_start", obj{"type": "content_block_start", "index": 0, "content_block": obj{"type": "text", "text": ""}})
		sse(w, "content_block_delta", obj{"type": "content_block_delta", "index": 0, "delta": obj{"type": "text_delta", "text": block["text"]}})
	} else {
		input, _ := json.Marshal(block["input"])
		sse(w, "content_block_start", obj{"type": "content_block_start", "index": 0,
			"content_block": obj{"type": "tool_use", "id": block["id"], "name": block["name"], "input": obj{}}})
		sse(w, "content_block_delta", obj{"type": "content_block_delta", "index": 0, "delta": obj{"type": "input_json_delta", "partial_json": string(input)}})
	}
	sse(w, "content_block_stop", obj{"type": "content_block_stop", "index": 0})
	sse(w, "message_delta", obj{"type": "message_delta", "delta": obj{"stop_reason": stop, "stop_sequence": nil}, "usage": obj{"output_tokens": 7}})
	sse(w, "message_stop", obj{"type": "message_stop"})
}

// shellCall picks the shell tool this Codex version offers and the form of its arguments.
func shellCall(body []byte) (name, arguments string) {
	var req struct {
		Tools []struct {
			Name string `json:"name"`
			Type string `json:"type"`
		} `json:"tools"`
	}
	_ = json.Unmarshal(body, &req)
	for _, tool := range req.Tools {
		switch tool.Name {
		case "shell_command":
			return tool.Name, `{"command":"` + shellCommand + `"}`
		case "exec_command":
			return tool.Name, `{"cmd":"` + shellCommand + `"}`
		case "shell", "container.exec":
			return tool.Name, `{"command":["bash","-lc","` + shellCommand + `"]}`
		}
	}
	return "", ""
}

func openai(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	text := string(body)
	if strings.Contains(text, "SPIKE-ERROR") {
		logRequest(r, body, "401")
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(401)
		fmt.Fprint(w, `{"error":{"message":"spike: the key is refused","type":"invalid_request_error","code":"invalid_api_key"}}`)
		return
	}
	var item obj
	result := lastToolResult(body, "function_call_output")
	name, arguments := shellCall(body)
	switch {
	case strings.Contains(text, "SPIKE-TOOL") && result == "" && name != "":
		item = obj{"type": "function_call", "id": "fc_spike1", "call_id": "call_spike1", "name": name, "arguments": arguments}
	case strings.Contains(text, "SPIKE-TOOL") && result != "":
		item = obj{"type": "message", "id": "msg_spike1", "role": "assistant",
			"content": []any{obj{"type": "output_text", "text": "SPIKE-DONE tool result: " + result}}}
	case strings.Contains(text, "SPIKE-TEXT"):
		item = obj{"type": "message", "id": "msg_spike1", "role": "assistant",
			"content": []any{obj{"type": "output_text", "text": "SPIKE-ANSWER forty-two"}}}
	default:
		item = obj{"type": "message", "id": "msg_spike1", "role": "assistant",
			"content": []any{obj{"type": "output_text", "text": "ok"}}}
	}
	logRequest(r, body, fmt.Sprint("answer ", item["type"], " ", name))
	w.Header().Set("Content-Type", "text/event-stream")
	sse(w, "response.created", obj{"type": "response.created", "response": obj{"id": "resp_spike"}})
	sse(w, "response.output_item.done", obj{"type": "response.output_item.done", "output_index": 0, "item": item})
	sse(w, "response.completed", obj{"type": "response.completed", "response": obj{"id": "resp_spike", "output": []any{},
		"usage": obj{"input_tokens": 12, "input_tokens_details": obj{"cached_tokens": 0}, "output_tokens": 7,
			"output_tokens_details": obj{"reasoning_tokens": 0}, "total_tokens": 19}}})
}

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: standin <port> <log file>")
		os.Exit(2)
	}
	var err error
	if logFile, err = os.OpenFile(os.Args[2], os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/messages", anthropic)
	mux.HandleFunc("/v1/messages/count_tokens", func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		logRequest(r, body, "count")
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"input_tokens":12}`)
	})
	mux.HandleFunc("/v1/responses", openai)
	// The benchmark driver gives a random word at the start and asks for it, to know that the
	// program on the port is this one.
	mux.HandleFunc("/standin/word", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, os.Getenv("AVIARY_STANDIN_WORD"))
	})
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		logRequest(r, body, "404")
		http.NotFound(w, r)
	})
	if err := http.ListenAndServe("127.0.0.1:"+os.Args[1], mux); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
