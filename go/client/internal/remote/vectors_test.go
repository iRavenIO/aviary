package remote

import (
	"bytes"
	"encoding/hex"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"flag"
	"io"
	"os"
	"reflect"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/client/internal/stand"
	"github.com/iRavenIO/aviary/go/files/live"
)

var write = flag.Bool("write", false, "write the vectors anew")

const vectorsFile = fixtures + "/remote-vectors/messages.json"

// vector is one frame as it goes over the socket.
type vector struct {
	Name string `json:"name"`
	// From is daemon or helper.
	From string `json:"from"`
	// Message is the text of the envelope. It is not there when the frame itself is bad.
	Message string `json:"message,omitempty"`
	Hex     string `json:"hex"`
	// Refused says that who reads it takes it for a fault.
	Refused bool `json:"refused,omitzero"`
}

// bodies has the form of each message, by who sends it.
var bodies = map[string]map[string]any{
	"daemon": {"open": open{}, "new-key": none{}, "token": token{}, "create": create{}, "input": input{}, "secrets": secrets{}, "get": aRun{}, "stop": aRun{},
		"result": aRun{}, "list": list{}, "follow": follow{}, "attach": attach{}, "taken": taken{}, "type": typed{}, "type-end": none{}, "resize": resize{},
		"cancel": none{}, "signal": signal{}, "fetch": fetch{}, "export": export{}, "verify": verify{}, "remove": remove{}, "renew": aRun{},
		"change-settings": change{}, "control": control{}, "access-requests": aRun{}, "answer-access": answerAccess{},
		"new-line": newLine{}, "line": holdLine{}, "reply": reply{}, "choose": choose{}, "undo-folder": undo{},
		"pack": pack{}, "take-changes": pack{}},
	"helper": {"hello": hello{}, "answer": nil, "error": failure{}, "event": event{}, "waiting": waiting{}, "attached": client.Attached{}, "output": output{},
		"gap": gap{}, "accepted": accepted{}, "unsure": unsure{},
		"line": lineUp{}, "ask-host": askHost{}, "ask-sign": askSign{}, "ask-agent": askAgent{}, "ask-sign-in": askSignIn{}, "question-over": closeQuestion{},
		"model-call": modelCall{}, "folder": folderStatus{}},
}

func samples(t *testing.T) (out []vector) {
	t.Helper()
	add := func(from, name, kind string, id uint64, body any) {
		b, err := frameOf(kind, id, body)
		if err != nil {
			t.Fatal(err)
		}
		out = append(out, vector{Name: name, From: from, Message: string(b[4:]), Hex: hex.EncodeToString(b)})
	}
	bad := func(name, message string) {
		b := append([]byte{0, 0, 0, byte(len(message))}, message...)
		out = append(out, vector{Name: name, From: "daemon", Message: message, Hex: hex.EncodeToString(b), Refused: true})
	}
	sum, exit, three := client.Digest([]byte("a")), 0, int64(3)
	run, use := stand.Run, client.SecretUse{Hosts: []string{"npm.example.com"}, Header: "authorization", Format: "Bearer {secret}", Variable: "TOKEN"}

	add("daemon", "a place that is a core, through a relay", "open", 1, open{Place: place{Relay: "https://cluster.example.com/relay", CA: "PEM", Fingerprint: sum, Identity: "{}", CreatedBy: "alice"}, Key: "PEM", Token: "abc"})
	add("daemon", "a place that is a cluster", "open", 1, open{Place: place{Relay: "https://cluster.example.com/relay", CA: "PEM", Fingerprint: sum, Identity: "{}", API: "https://cluster.example.com", Namespace: "team"}, Key: "PEM", Token: "abc"})
	add("daemon", "a place behind a server", "open", 1, open{Place: place{Server: "https://runs.example.com", Fingerprint: sum, Identity: "{}"}, Token: "abc"})
	add("daemon", "a key for a new access", "new-key", 1, none{})
	add("daemon", "a token that was renewed", "token", 2, token{"def"})
	add("daemon", "a new run", "create", 3, create{Request: jsontext.Value(`{"program":{"kind":"command","argv":["true"]},"interaction":"none","life":"task"}`), Key: "0123456789abcdef"})
	add("daemon", "an input from memory", "input", 4, input{Run: run, Name: "prompt", Data: []byte("do it")})
	add("daemon", "an input from a file", "input", 5, input{Run: run, Name: "files", File: "in.tar.gz"})
	add("daemon", "a secret", "secrets", 6, secrets{Run: run, RequestDigest: sum, Secrets: []secret{{Name: "npm", Use: use, Value: []byte("not a secret")}}})
	add("daemon", "one run", "get", 7, aRun{run})
	add("daemon", "the end of a run", "stop", 8, aRun{run})
	add("daemon", "what came out", "result", 9, aRun{run})
	add("daemon", "the runs", "list", 10, list{After: "next", Limit: 50, States: []string{"running"}})
	add("daemon", "the log from a record on", "follow", 11, follow{Run: run, After: 41, Head: sum})
	add("daemon", "events that were taken", "taken", 11, taken{Event: 3})
	add("daemon", "a terminal", "attach", 12, attach{Run: run, Exec: "main", Stdout: 1024})
	add("daemon", "output that was taken", "taken", 12, taken{Stream: 1, Position: 2048})
	add("daemon", "typed", "type", 12, typed{[]byte("ls\r")})
	add("daemon", "nothing more is typed", "type-end", 12, none{})
	add("daemon", "a size", "resize", 12, resize{80, 24})
	add("daemon", "a request taken back", "cancel", 12, none{})
	add("daemon", "a signal", "signal", 13, signal{Run: run, Exec: "main", Signal: "SIGINT"})
	add("daemon", "other network rules", "change-settings", 13, change{Run: run, Settings: map[string]jsontext.Value{"run.network.allow": jsontext.Value(`["example.com"]`)}})
	add("daemon", "a control", "control", 13, control{Run: run, Control: "mode", Value: "plan"})
	add("daemon", "what the program asks for", "access-requests", 13, aRun{Run: run})
	add("daemon", "an answer", "answer-access", 13, answerAccess{Run: run, Request: "req_0123456789ab", Answer: "once"})
	add("daemon", "a part of the result into a file", "fetch", 14, fetch{Run: run, Part: "patch", File: "a.patch", Bytes: 7, Digest: sum})
	add("daemon", "the log into a file", "export", 15, export{Run: run, Force: true, File: "log.jsonl"})
	add("daemon", "the check of the log of the place", "verify", 16, verify{Run: run})
	add("daemon", "the check of a log in a file", "verify", 17, verify{Run: run, File: "log.jsonl"})
	add("daemon", "the end of the records", "remove", 18, remove{Run: run, Reason: "The project ended"})
	add("daemon", "another day of access to a run of a cluster", "renew", 19, aRun{run})

	folder := client.KeptFolder{Dir: "/Users/a/project", State: "/Users/a/state"}
	add("daemon", "a line for all that a run can ask", "new-line", 20, newLine{SignWith: "ssh-ed25519 AAAA", Model: &client.KeptModel{Agent: "codex", Slot: "openai-chatgpt", Choice: "chatgpt-mac"}, Folder: &folder})
	add("daemon", "the line of a run is held", "line", 21, holdLine{Kept: jsontext.Value(`{"own":"AA=="}`), Run: run, RequestDigest: sum, Resources: "/Applications/Aviary.app/Contents/Resources"})
	add("daemon", "a server that the person knows", "reply", 21, reply{Question: 1, Known: "same"})
	add("daemon", "the answer of the person", "reply", 21, reply{Question: 2, Answer: "once"})
	add("daemon", "what the SSH agent said", "reply", 21, reply{Question: 3, Data: []byte{5}})
	add("daemon", "the sign-in of this Mac", "reply", 21, reply{Question: 4, Token: "not a secret", Account: "account"})
	add("daemon", "a sign-in that ran out", "reply", 21, reply{Question: 5, Over: true})
	add("daemon", "a question without an answer", "reply", 21, reply{Question: 6, Failed: true})
	add("daemon", "the version of the run", "choose", 22, choose{Folder: folder, Take: "run", Paths: []string{"a.txt"}})
	add("daemon", "the folder as it was", "undo-folder", 23, undo{Folder: folder})

	add("daemon", "the files of a project", "pack", 24, pack{"/data/runs/a/workspace", "files.tar.gz"})
	add("daemon", "the changed files of a run", "take-changes", 25, pack{"/data/runs/a/workspace", "changes.tar.gz"})

	add("helper", "the archive of a project", "answer", 24, packed{stored{10, sum}, map[string]string{"out": "it is a link that leads out of the folder"}})
	add("helper", "the line stands", "line", 21, lineUp{true})
	add("helper", "the key of a server", "ask-host", 21, askHost{1, "git.example.com", []byte{1}})
	add("helper", "a sign-in at a server", "ask-sign", 21, askSign{Question: 2, Key: "SHA256:a", User: "git", Host: "git.example.com", HostKey: "SHA256:b", HostChecked: true})
	add("helper", "a commit", "ask-sign", 21, askSign{Question: 2, Key: "SHA256:a", Git: true, OnceOnly: true})
	add("helper", "a message for the SSH agent", "ask-agent", 21, askAgent{3, []byte{13}})
	add("helper", "the sign-in is needed", "ask-sign-in", 21, askSignIn{4})
	add("helper", "nobody needs the answer any more", "question-over", 21, closeQuestion{2})
	add("helper", "a call of the model", "model-call", 21, modelCall{Method: "POST", Path: "/v1/messages", Status: 200})
	add("helper", "the state of a folder", "folder", 21, folderStatus{Status: live.Status{Files: 3, Took: 1, Conflicts: []string{"a.txt"}, Left: map[string]string{".env": "it often holds a secret"}}, Waiting: 1, Stays: 1})
	add("helper", "a line that was made", "answer", 20, madeLine{Line: client.Line{Pin: sum, Channels: []string{"sign"}}, Kept: jsontext.Value(`{"own":"AA=="}`)})
	add("helper", "what the person changed later stays", "answer", 23, undone{[]string{"a.txt"}})
	add("helper", "the first message", "hello", 0, hello{version})
	add("helper", "nothing to say but that it is done", "answer", 1, none{})
	add("helper", "a new key", "answer", 1, newKey{Key: "PEM", PublicKey: "BASE64"})
	add("helper", "a run that was created", "answer", 3, created{Run: jsontext.Value(`{"id":"` + run + `","state":"waiting"}`), RequestDigest: sum})
	add("helper", "an error of the place", "error", 7, failure{Code: "run_not_found", Message: "There is no such run.", Status: 404})
	add("helper", "no connection", "error", 7, failure{Code: "no_connection", Message: "EOF", Passing: true})
	add("helper", "a state", "event", 11, event{Number: 1, Kind: "state", Data: []byte(`{"state":"running","since":"2026-12-24T10:00:00.000Z"}`)})
	add("helper", "a record", "event", 11, event{Number: 2, Kind: "record", Record: 42, Data: []byte(`{"seq":42,"summary":"ü <&>"}`)})
	add("helper", "a seal", "event", 11, event{Number: 3, Kind: "seal", Verified: 42, Data: []byte(`{"schema":"aviary-seal/v2"}`)})
	add("helper", "a break", "waiting", 11, waiting{Code: "no_connection", Message: "EOF", AgainMS: 250})
	add("helper", "the end of a log", "answer", 11, followed{Record: 42, Verified: 42})
	add("helper", "a connection to a program", "attached", 12, client.Attached{Exec: "main", Terminal: true, Input: true, Filter: true, Stdout: 1024})
	add("helper", "output", "output", 12, output{Stream: 1, Position: 1024, Data: []byte("a\x1b[0m\xff")})
	add("helper", "output that is gone", "gap", 12, gap{Stream: 1, From: 1028, To: 4096})
	add("helper", "input that the program took", "accepted", 12, accepted{Bytes: 3})
	add("helper", "input that nobody can tell about", "unsure", 12, unsure{Bytes: 3, End: true, Reason: "break"})
	add("helper", "the end of a program", "answer", 12, exited{Exit: jsontext.Value(`{"reason":"exited","exit_status":` + string(rune('0'+exit)) + `}`)})
	add("helper", "a file that was written", "answer", 14, stored{Bytes: 1, Digest: sum})
	add("helper", "a good log", "answer", 16, verdict{Good: true, Records: 3, SealedThrough: &three})
	add("helper", "a log with a fault", "answer", 17, verdict{Records: 2, Faults: []string{"not-ended"}, Losses: map[string]int{"net": 2}})

	bad("another version", `{"version":2,"type":"get","id":1,"body":{"run":"`+run+`"}}`)
	bad("a member twice", `{"version":1,"type":"get","id":1,"body":{"run":"a","run":"`+run+`"}}`)
	bad("a member in another case", `{"version":1,"type":"get","id":1,"body":{"Run":"`+run+`"}}`)
	bad("a member that is not known", `{"version":1,"type":"get","id":1,"body":{"run":"`+run+`","x":1}}`)
	bad("no body", `{"version":1,"type":"new-key","id":1}`)
	bad("something after the message", `{"version":1,"type":"new-key","id":1,"body":{}} `+`x`)
	bad("base64 with a space", `{"version":1,"type":"type","id":1,"body":{"data":"YQ= ="}}`)
	bad("text that is no UTF-8", "{\"version\":1,\"type\":\"token\",\"id\":1,\"body\":{\"token\":\"\xff\"}}")
	for name, b := range map[string]string{"no byte": "00000000", "larger than a frame may be": "00100001", "cut off": "000000057b"} {
		out = append(out, vector{Name: name, From: "daemon", Hex: b, Refused: true})
	}
	return out
}

// The daemon is written in another language. Both sides are held against the file.
func TestVectors(t *testing.T) {
	if *write {
		all := samples(t)
		for i := range all { // JSON has no such text, and the bytes are there
			if strings.Contains(all[i].Message, "\xff") {
				all[i].Message = ""
			}
		}
		b, err := json.Marshal(all, json.Deterministic(true), jsontext.WithIndent("  "))
		if err == nil {
			err = os.WriteFile(vectorsFile, append(b, '\n'), 0o644) //nolint:gosec // public
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	b, err := os.ReadFile(vectorsFile)
	var all []vector
	if err = errors.Join(err, json.Unmarshal(b, &all, json.RejectUnknownMembers(true))); err != nil {
		t.Fatal(err)
	}
	seen := map[string]bool{}
	for _, v := range all {
		raw, err := hex.DecodeString(v.Hex)
		if err != nil {
			t.Fatal(err)
		}
		payload, err := readFrame(bytes.NewReader(raw))
		var e envelope
		if err == nil {
			if v.Message != "" && string(payload) != v.Message {
				t.Errorf("%s: the bytes are not the message", v.Name)
			}
			e, err = readEnvelope(payload)
		}
		form, known := bodies[v.From][e.Type]
		var again any = e.Body
		if err == nil && form != nil {
			into := reflect.New(reflect.TypeOf(form))
			err, again = read(e.Body, into.Interface()), into.Interface()
		}
		if (err != nil) != v.Refused {
			t.Errorf("%s: refused is %v: %v", v.Name, v.Refused, err)
		}
		if v.Refused || err != nil {
			continue
		}
		if !known {
			t.Errorf("%s: %s is not a message of the %s", v.Name, e.Type, v.From)
		}
		seen[v.From+" "+e.Type] = true
		if b, err := frameOf(e.Type, e.ID, again); err != nil || !bytes.Equal(b, raw) {
			t.Errorf("%s: written again it is %q, %v", v.Name, b, err)
		}
	}
	for from, kinds := range bodies {
		for kind := range kinds {
			if !seen[from+" "+kind] {
				t.Errorf("no vector has %s of the %s", kind, from)
			}
		}
	}
	// The forms in the file are those of this code today.
	have := map[string]string{}
	for _, v := range all {
		have[v.Name] = v.Hex
	}
	for _, v := range samples(t) {
		if have[v.Name] != v.Hex {
			t.Errorf("%s: the file has another frame; see the README", v.Name)
		}
	}
	if _, err := readFrame(strings.NewReader("")); !errors.Is(err, io.EOF) {
		t.Error("an end between two frames is no fault")
	}
}
