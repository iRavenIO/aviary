// Package stand is a place for tests: one run, in memory, behind a server of this process. It answers in the forms of
// api/run/v1 and has the test keys of tests/fixtures/record-vectors, which are no secret.
package stand

import (
	"crypto/hpke"
	"crypto/sha1" //nolint:gosec // RFC 6455
	"crypto/sha512"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

// Run is the run of the vectors.
const Run = "run_01HZ0000000000000000000000"

// Token is what a caller of the stand shows.
const Token = "the-token-of-the-tests"

// Caller is the name under which the place knows who has the token.
const Caller = "system:serviceaccount:ci:build"

// Keys are the seal keys of one core.
type Keys struct {
	Signers []record.Signer
	Public  []record.PublicKey
}

// TestKeys reads the pairs of the vectors: 0 is the core that signed them, 1 is somebody else.
func TestKeys(t *testing.T, fixtures string, i int) Keys {
	t.Helper()
	text, err := os.ReadFile(filepath.Join(fixtures, "record-vectors", "test-keys.json"))
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Keys []struct {
			Seed []byte `json:"ml_dsa_87_seed"`
			P384 []byte `json:"p384_private_key"`
		} `json:"keys"`
	}
	if err := json.Unmarshal(text, &file); err != nil {
		t.Fatal(err)
	}
	var out Keys
	// In the order in which a core shows them.
	for _, key := range []struct {
		alg     string
		private []byte
	}{{record.AlgMLDSA87, file.Keys[i].Seed}, {record.AlgECDSAP384, file.Keys[i].P384}} {
		s, err := record.NewSigner(key.alg, key.private)
		if err != nil {
			t.Fatal(err)
		}
		out.Signers, out.Public = append(out.Signers, s), append(out.Public, s.Public())
	}
	return out
}

// Identity gives what the core shows of itself, and its fingerprint.
func (k Keys) Identity(t *testing.T) (text []byte, fingerprint string) {
	t.Helper()
	pin := []record.Member{record.Field("schema", record.TextValue("aviary-core-keys/v1"))}
	var list []record.Value
	for _, key := range k.Public {
		pin = append(pin, record.Field(key.Algorithm(), record.TextValue(key.ID())))
		list = append(list, record.ObjectValue(record.Field("alg", record.TextValue(key.Algorithm())),
			record.Field("public_key", record.TextValue(base64.StdEncoding.EncodeToString(key.Raw())))))
	}
	text, err := record.ObjectValue(record.Field("schema", record.TextValue("aviary-core-identity/v1")),
		record.Field("device_id", record.TextValue("0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10")),
		record.Field("keys", record.ArrayValue(list...))).Canonical()
	if err != nil {
		t.Fatal(err)
	}
	covered, err := record.ObjectValue(pin...).Canonical()
	if err != nil {
		t.Fatal(err)
	}
	return text, digest(covered)
}

func digest(data []byte) string {
	sum := sha512.Sum384(data)
	return "sha384:" + hex.EncodeToString(sum[:])
}

// Place is the stand. A test changes its members before the first call.
type Place struct {
	*httptest.Server
	Core Keys
	// Statement changes what the core signs. Nil leaves it.
	Statement func(body map[string]any)
	// Sign, if there is one, makes the signed object about the key for secrets in the place of this stand-in.
	Sign func(request string, secretKey []byte) []byte
	// Answer changes the signed answer after that.
	Answer func(answer map[string]any)
	// Stdout and Stderr are what the program writes, in frames of this many bytes.
	Stdout, Stderr string
	Piece          int
	// CutAfter breaks the first connection of the terminal after so many frames of output.
	CutAfter int
	// NotYet is how many times the terminal is refused before it opens.
	NotYet int
	// Preparing is how many times the place refuses what a client sends, because the machine is not ready yet.
	Preparing int
	// EndFirst ends the run when somebody attaches, and Slow is the pause before each frame of output.
	EndFirst bool
	Slow     time.Duration
	// Signal ends the program by this signal and not with a status, and Fails ends the run before the program started.
	Signal string
	Fails  bool
	// Ending keeps a run that is not over in the state ending.
	Ending bool
	// Booting keeps a run that is not over in the state preparing, as long as its machine gets ready. Somebody who follows
	// from then on is shown the output; afterwards the terminal is refused, as for a program that was over at once.
	Booting bool
	// Kept is the first byte of the output that is still there.
	Kept int
	// Export is the log. Parts are the parts of the result, and Result is added to its answer.
	Export []byte
	// Slowly, if there is one, holds back the log until it is closed.
	Slowly chan struct{}
	Parts  map[string]string
	Result map[string]any
	// Partial says that the end could not be collected whole.
	Partial bool
	// Lost makes the first answer to each call that changes something get lost after it was done.
	Lost bool
	// Status is the exit status of the program.
	Status int
	// Lie replaces the bytes of a part.
	Lie string
	// Live is the log and a program that takes input.
	Live Live

	t       *testing.T
	private hpke.PrivateKey
	mu      sync.Mutex
	dropped map[string]bool
	created map[string]string
	request map[string]json.RawMessage
	inputs  map[string][]byte
	secrets map[string]string
	cut     bool
	ended   chan struct{}
	once    sync.Once
	puts    int
}

// New starts a stand.
func New(t *testing.T, fixtures string) *Place {
	t.Helper()
	private, err := hpke.MLKEM1024P384().GenerateKey()
	if err != nil {
		t.Fatal(err)
	}
	p := &Place{t: t, Core: TestKeys(t, fixtures, 0), private: private, Piece: 1000, dropped: map[string]bool{},
		created: map[string]string{}, inputs: map[string][]byte{}, secrets: map[string]string{}, ended: make(chan struct{})}
	mux := http.NewServeMux()
	for path, do := range map[string]http.HandlerFunc{
		"POST /v1alpha1/runs": p.create,
		"GET /v1alpha1/runs": func(w http.ResponseWriter, r *http.Request) {
			p.say(w, r, `{"runs":[],"next_cursor":null}`)
		},
		"POST /v1alpha1/runs/{run}/remove": func(w http.ResponseWriter, r *http.Request) {
			p.say(w, r, `{"id":"`+Run+`","removed_at":"x","events":1,"head":{}}`)
		},
		"POST /v1alpha1/runs/{run}/result/remove": func(w http.ResponseWriter, r *http.Request) {
			p.say(w, r, `{"id":"`+Run+`","removed_at":"2026-12-01T10:00:00.000Z","by":"creator","files":3}`)
		},
		"PATCH /v1alpha1/runs/{run}/settings": func(w http.ResponseWriter, r *http.Request) { p.say(w, r, `{"settings":{}}`) },
		"POST /v1alpha1/runs/{run}/controls":  func(w http.ResponseWriter, r *http.Request) { p.say(w, r, `{"control":"mode","value":"plan"}`) },
		"GET /v1alpha1/runs/{run}/access-requests": func(w http.ResponseWriter, r *http.Request) {
			p.say(w, r, `{"access_requests":[{"id":"req_1","kind":"host","target":"new.example.com:443\u001b[2J","reason":"to look\u001b]0;x","raised_at":"2026-12-01T10:00:00Z","expires_at":"2026-12-01T10:02:00Z","answers":["deny","once"]}]}`)
		},
		"POST /v1alpha1/runs/{run}/access-requests/{request}/answer": func(w http.ResponseWriter, r *http.Request) {
			p.say(w, r, `{"id":"req_1","answer":"once"}`)
		},
		"POST /v1alpha1/runs/{run}/execs/{exec}/signal": func(w http.ResponseWriter, r *http.Request) {
			p.say(w, r, `{"id":"main","kind":"exec","state":"running"}`)
		},
		"GET /v1alpha1/runs/{run}":                func(w http.ResponseWriter, _ *http.Request) { p.send(w, 200, p.run()) },
		"POST /v1alpha1/runs/{run}/stop":          func(w http.ResponseWriter, _ *http.Request) { p.End(); p.send(w, 200, p.run()) },
		"GET /v1alpha1/runs/{run}/inputs/{name}":  p.input,
		"PUT /v1alpha1/runs/{run}/inputs/{name}":  p.input,
		"GET /v1alpha1/runs/{run}/sealing-key":    p.sealingKey,
		"PUT /v1alpha1/runs/{run}/secrets/{name}": p.secret,
		"GET /v1alpha1/runs/{run}/events/follow":  p.events,
		"GET /v1alpha1/runs/{run}/terminal":       p.terminal,
		"GET /v1alpha1/runs/{run}/result":         p.result,
		"GET /v1alpha1/runs/{run}/result/{part}":  p.part,
		"GET /v1alpha1/runs/{run}/export": func(w http.ResponseWriter, _ *http.Request) {
			if p.Slowly != nil {
				<-p.Slowly
			}
			_, _ = w.Write(p.Export)
		},
	} {
		mux.HandleFunc(path, do)
	}
	p.Server = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+Token {
			p.fail(w, 401, "invalid_access", "Who are you?")
			return
		}
		if id := strings.Split(r.URL.Path+"///", "/")[3]; id != "" && id != Run {
			p.fail(w, 404, "run_not_found", "There is no such run.")
			return
		}
		key := r.Method + r.URL.Path
		p.mu.Lock()
		lose := p.Lost && r.Method != http.MethodGet && !p.dropped[key]
		p.dropped[key] = true
		p.mu.Unlock()
		if lose {
			mux.ServeHTTP(httptest.NewRecorder(), r)
			panic(http.ErrAbortHandler)
		}
		mux.ServeHTTP(w, r)
	}))
	t.Cleanup(func() { p.End(); p.CloseClientConnections(); p.Close() })
	return p
}

// File writes the files of a person who pinned this place, and gives the path of the place's file.
func (p *Place) File(pinned Keys) string {
	p.t.Helper()
	dir := p.t.TempDir()
	identity, fingerprint := pinned.Identity(p.t)
	place, err := json.Marshal(map[string]string{"server": p.URL, "ca_file": "ca.pem", "token_file": "token",
		"fingerprint": fingerprint, "identity_file": "identity.json", "created_by": Caller})
	if err != nil {
		p.t.Fatal(err)
	}
	ca := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: p.Certificate().Raw})
	for name, data := range map[string][]byte{"place.json": place, "ca.pem": ca, "token": []byte(Token + "\n"), "identity.json": identity} {
		if err := os.WriteFile(filepath.Join(dir, name), data, 0o600); err != nil {
			p.t.Fatal(err)
		}
	}
	return filepath.Join(dir, "place.json")
}

// End ends the run.
func (p *Place) End() { p.once.Do(func() { close(p.ended) }) }

// Secrets gives the values as the injector of the run opened them.
func (p *Place) Secrets() map[string]string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.secrets
}

// Input gives what arrived of an input.
func (p *Place) Input(name string) []byte {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.inputs[name]
}

// Runs says how many runs were created.
func (p *Place) Runs() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.created)
}

func (p *Place) send(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func (p *Place) fail(w http.ResponseWriter, status int, code, message string) {
	p.send(w, status, map[string]any{"error": map[string]string{"code": code, "message": message, "request_id": "rqs_" + Run[4:]}})
}

func (p *Place) create(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	key := r.Header.Get("Idempotency-Key")
	p.mu.Lock()
	before, again := p.created[key]
	if !again {
		p.created[key] = string(body)
		_ = json.Unmarshal(body, &p.request)
	}
	p.mu.Unlock()
	if again && before != string(body) {
		p.fail(w, 409, "idempotency_conflict", "This idempotency key was used for another request.")
		return
	}
	p.send(w, 201, p.run())
}

// missing is true while the run waits for something. The caller holds the lock.
func (p *Place) missing() bool {
	var in map[string]struct{ Bytes int }
	_ = json.Unmarshal(p.request["inputs"], &in)
	for name, want := range in {
		if len(p.inputs[name]) < want.Bytes {
			return true
		}
	}
	var secrets []json.RawMessage
	_ = json.Unmarshal(p.request["secrets"], &secrets)
	return len(p.secrets) < len(secrets)
}

func (p *Place) state() string {
	select {
	case <-p.ended:
		if p.Fails {
			return "failed"
		}
		return "completed"
	default:
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.missing() {
		return "waiting"
	}
	if p.Booting {
		return "preparing"
	}
	if p.Ending {
		return "ending"
	}
	return "running"
}

func (p *Place) run() map[string]any {
	out := map[string]any{"id": Run, "state": p.state(), "state_since": "2026-12-24T10:00:00.000Z", "created_at": "2026-12-24T10:00:00.000Z",
		"created_by": map[string]string{"kind": "key", "id": Caller, "vouched_by": "cluster"},
		"program":    map[string]any{"kind": "command", "argv": []string{"true"}}, "interaction": "none", "life": "task", "level": "vm", "max_minutes": nil}
	if out["state"] == "completed" {
		out["end"] = map[string]any{"reason": "exited", "exit_status": p.Status}
		out["ended_at"] = "2026-12-24T10:01:00.000Z"
		if p.Signal != "" {
			out["end"] = map[string]any{"reason": "exited", "signal": p.Signal}
		}
	}
	if out["state"] == "failed" {
		out["end"], out["ended_at"] = map[string]any{"reason": "not_started"}, "2026-12-24T10:01:00.000Z"
		out["failure"] = map[string]string{"code": "start_failed", "message": "The image could not be read."}
	}
	return out
}

func (p *Place) input(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("name")
	var want map[string]struct {
		Bytes  int
		Digest string
	}
	body, _ := io.ReadAll(r.Body)
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.Preparing > 0 {
		p.Preparing--
		p.send(w, 409, map[string]any{"error": map[string]any{"code": "wrong_state", "message": "The run is not in a state that allows this.",
			"request_id": "rqs_" + Run[4:], "details": map[string]string{"state": "preparing"}}})
		return
	}
	_ = json.Unmarshal(p.request["inputs"], &want)
	if r.Method == http.MethodPut {
		p.puts++
		if at, _ := strconv.Atoi(r.URL.Query().Get("position")); at != len(p.inputs[name]) {
			p.fail(w, 409, "wrong_position", "The next byte is another one.")
			return
		}
		p.inputs[name] = append(p.inputs[name], body...)
	}
	have, state := p.inputs[name], "partial"
	if len(have) >= want[name].Bytes {
		state = "complete"
		if digest(have) != want[name].Digest {
			p.fail(w, 422, "digest_mismatch", "These are other bytes.")
			return
		}
	}
	p.send(w, 200, map[string]any{"input": name, "state": state, "received_bytes": len(have), "bytes": want[name].Bytes})
}

func (p *Place) sealingKey(w http.ResponseWriter, _ *http.Request) {
	now := time.Now()
	body := map[string]any{"schema": "aviary-run-key/v2", "device_id": "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10", "run_id": Run, "keeper": 1, "request_digest": p.asked(), "created_by": Caller,
		"ts": now.UnixMicro(), "expires": now.Add(time.Hour).UnixMicro(),
		"keys": []any{map[string]any{"use": "session", "alg": "ecdsa-p384", "public": make([]byte, 96)},
			map[string]any{"use": "secret", "alg": "mlkem1024-p384", "public": p.private.PublicKey().Bytes()}}}
	if p.Statement != nil {
		p.Statement(body)
	}
	text, _ := json.Marshal(body)
	value, err := record.ParsePlain(text, 1<<20)
	if err != nil {
		p.t.Error(err)
	}
	signed, err := record.Sign(record.PrefixRunKeyV2, value, p.Core.Signers...)
	if err != nil {
		p.t.Error(err)
	}
	if p.Sign != nil {
		signed = p.Sign(p.asked(), p.private.PublicKey().Bytes())
	}
	// The core signs one object. The keeper gives its two halves, over which the signatures are the same.
	whole, err := record.Parse(signed, 1<<20)
	if err != nil {
		p.t.Error(err)
	}
	statement, _ := record.ObjectValue(slices.DeleteFunc(slices.Clone(whole.Members()), func(m record.Member) bool { return m.Name == "signatures" })...).Canonical()
	var form struct {
		Signatures []struct {
			Alg   string `json:"alg"`
			KeyID string `json:"key_id"`
			Sig   []byte `json:"sig"`
		} `json:"signatures"`
	}
	_ = json.Unmarshal(signed, &form)
	var list []any
	for _, s := range form.Signatures {
		list = append(list, map[string]any{"alg": strings.ToUpper(s.Alg), "key_id": s.KeyID, "signature": s.Sig})
	}
	answer := map[string]any{"statement": statement, "signatures": list}
	if p.Answer != nil {
		p.Answer(answer)
	}
	p.send(w, 200, answer)
}

// asked is the digest of the body that created the run, as it arrived.
func (p *Place) asked() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, body := range p.created {
		return digest([]byte(body))
	}
	return ""
}

func (p *Place) secret(w http.ResponseWriter, r *http.Request) {
	var sealed struct{ Enc, Ciphertext []byte }
	_ = json.NewDecoder(r.Body).Decode(&sealed)
	p.mu.Lock()
	defer p.mu.Unlock()
	var secrets []json.RawMessage
	_ = json.Unmarshal(p.request["secrets"], &secrets)
	for _, raw := range secrets {
		var secret struct{ Name string }
		_ = json.Unmarshal(raw, &secret)
		if secret.Name != r.PathValue("name") {
			continue
		}
		value, _ := record.ParsePlain(fmt.Appendf(nil, `{"run_id":%q,"secret":%s}`, Run, raw), 1<<20)
		info, _ := value.Canonical()
		plain, err := hpke.Open(p.private, hpke.HKDFSHA384(), hpke.AES256GCM(), append([]byte("aviary-secret/v1\n"), info...), append(sealed.Enc, sealed.Ciphertext...))
		if err != nil {
			p.fail(w, 422, "secret_unreadable", "This cannot be opened.")
			return
		}
		p.secrets[secret.Name] = string(plain)
		p.send(w, 200, map[string]string{"name": secret.Name, "state": "held"})
		return
	}
	p.fail(w, 404, "not_found", "There is no such secret.")
}

// events sends the state whenever it changes. It breaks off once, after the first record.
func (p *Place) events(w http.ResponseWriter, r *http.Request) {
	if p.Live.Records != nil {
		p.log(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	flow := http.NewResponseController(w)
	last := ""
	if r.URL.Query().Get("after") == "0" {
		_, _ = fmt.Fprintf(w, "event: state\ndata: {\"state\":\"preparing\",\"since\":\"x\"}\n\nid: 1\nevent: record\ndata: {}\n\n")
		return
	}
	for r.Context().Err() == nil {
		if now := p.state(); now != last {
			last = now
			_, _ = fmt.Fprintf(w, ": keep\n\nevent: state\ndata: {\"state\":%q,\"since\":\"x\"}\n\n", now)
			_ = flow.Flush()
		}
		if last == "completed" || last == "failed" {
			_, _ = fmt.Fprintf(w, "event: end\ndata: {}\n\n")
			return
		}
		time.Sleep(2 * time.Millisecond)
	}
}

func (p *Place) result(w http.ResponseWriter, _ *http.Request) {
	out := map[string]any{"run_id": Run, "complete": !p.Partial, "collected_at": "2026-12-24T10:01:00.000Z", "from_machine": true}
	for name, value := range p.Result {
		out[name] = value
	}
	parts := []any{}
	for name, data := range p.Parts {
		parts = append(parts, map[string]any{"part": name, "bytes": len(data), "digest": digest([]byte(data))})
	}
	out["parts"] = parts
	p.send(w, 200, out)
}

// part sends one half at a time.
func (p *Place) part(w http.ResponseWriter, r *http.Request) {
	data, there := p.Parts[r.PathValue("part")]
	if !there {
		p.fail(w, 404, "not_found", "There is no such part.")
		return
	}
	if p.Lie != "" {
		data = p.Lie
	}
	at, _ := strconv.Atoi(r.URL.Query().Get("position"))
	if at > len(data) {
		p.fail(w, 416, "position_out_of_range", "There is no such byte.")
		return
	}
	_, _ = io.WriteString(w, data[at:at+(len(data)-at+1)/2])
}

func (p *Place) terminal(w http.ResponseWriter, r *http.Request) {
	if r.Header.Get("Sec-WebSocket-Protocol") != "aviary.stream.v1alpha1" {
		p.fail(w, 400, "invalid_request", "Name the subprotocol.")
		return
	}
	p.mu.Lock()
	p.NotYet--
	early := p.NotYet >= 0
	booting := p.Booting
	// A keeper that shows nothing before the start: its refusal is followed by the start.
	refused := booting && early
	if refused {
		p.Booting = false
	}
	p.mu.Unlock()
	if booting && !early {
		select {
		case <-p.ended:
			early = true
		default:
		}
	}
	if p.EndFirst && !refused {
		p.End()
	}
	if early {
		p.fail(w, 409, "wrong_state", "The run is cut off.")
		return
	}
	sum := sha1.Sum([]byte(r.Header.Get("Sec-WebSocket-Key") + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")) //nolint:gosec // RFC 6455
	w.Header().Set("Connection", "Upgrade")
	w.Header().Set("Upgrade", "websocket")
	w.Header().Set("Sec-WebSocket-Accept", base64.StdEncoding.EncodeToString(sum[:]))
	w.Header().Set("Sec-WebSocket-Protocol", "aviary.stream.v1alpha1")
	w.WriteHeader(http.StatusSwitchingProtocols)
	line, both, err := http.NewResponseController(w).Hijack()
	if err != nil {
		p.t.Error(err)
		return
	}
	defer func() { _ = line.Close() }()
	at := [3]int{}
	at[1], _ = strconv.Atoi(r.URL.Query().Get("stdout_position"))
	at[2], _ = strconv.Atoi(r.URL.Query().Get("stderr_position"))
	if p.Live.Echo {
		p.echo(line, both, at[1])
		return
	}
	from := max(at[1], p.Kept)
	Frame(line, 0x81, fmt.Appendf(nil, `{"exec_id":"main","terminal":false,"input":false,"terminal_filter":true,"stdin_position":0,"stdout_position":%d,"stderr_position":%d}`, from, at[2]))
	if from > at[1] {
		Frame(line, 0x84, number(number([]byte{1}, at[1]), from))
		at[1] = from
	}
	allowed, all := [3]int{}, [3]string{"", p.Stdout, p.Stderr}
	for sent := 0; at[1] < len(all[1]) || at[2] < len(all[2]); {
		i := 1
		if at[1] == len(all[1]) || at[2] < len(all[2]) && sent%2 == 1 {
			i = 2
		}
		for allowed[i] == 0 || at[i] >= allowed[i] {
			head := make([]byte, 6)
			if _, err := io.ReadFull(both, head); err != nil {
				return
			}
			data := make([]byte, head[1]&0x7f)
			if _, err := io.ReadFull(both, data); err != nil {
				return
			}
			for j := range data {
				data[j] ^= head[2+j%4]
			}
			if head[0] == 0x82 && len(data) == 10 && data[0] == 0x04 {
				allowed[data[1]] = int(binary.BigEndian.Uint64(data[2:]))
			}
		}
		time.Sleep(p.Slow)
		end := min(at[i]+p.Piece, len(all[i]), allowed[i])
		Frame(line, 0x81+byte(i), append(number(nil, at[i]), all[i][at[i]:end]...))
		at[i] = end
		sent++
		p.mu.Lock()
		cut := p.CutAfter > 0 && sent >= p.CutAfter && !p.cut
		p.cut = p.cut || cut
		p.mu.Unlock()
		if cut {
			return
		}
	}
	Frame(line, 0x86, number([]byte{1}, at[1]))
	Frame(line, 0x86, number([]byte{2}, at[2]))
	Frame(line, 0x87, fmt.Appendf(nil, `{"reason":"exited","exit_status":%d}`, p.Status))
	p.End()
	// The close with the code 1000. What the client still sends is read, or the system would reset the connection and take
	// the last frames with it.
	_, _ = line.Write([]byte{0x88, 2, 0x03, 0xe8})
	_ = line.SetReadDeadline(time.Now().Add(5 * time.Second))
	_, _ = io.Copy(io.Discard, both)
}

func number(to []byte, n int) []byte { return binary.BigEndian.AppendUint64(to, uint64(n)) }

// Frame writes one frame of the stream as two frames of a WebSocket, with a ping between.
func Frame(line net.Conn, kind byte, data []byte) {
	data = append([]byte{kind}, data...)
	half := len(data) / 2
	_, _ = line.Write(piece(0x02, data[:half]))
	_, _ = line.Write([]byte{0x89, 0})
	_, _ = line.Write(piece(0x80, data[half:]))
}

func piece(first byte, data []byte) []byte {
	return append(binary.BigEndian.AppendUint16([]byte{first, 126}, uint16(len(data))), data...)
}
