package cluster

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/internal/testkeys"
	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/core/session"
)

const (
	runA = "run_01HZ0000000000000000000000"
	runB = "run_01HZ0000000000000000000001"
	runC = "run_01HZ0000000000000000000002"
)

var noon = time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)

func must[T any](value T, err error) T {
	if err != nil {
		panic(err)
	}
	return value
}

// newKey gives a public key as an access has it, and its pin.
func newKey() (public, pin string) {
	leaf := must(session.NewKey()).Leaf
	return base64.StdEncoding.EncodeToString(leaf.RawSubjectPublicKeyInfo), session.PinOf(leaf)
}

// place is a source in memory. Its parts are changed as a test likes.
type place struct {
	Source
	mu    sync.Mutex
	raw   Raw
	err   error
	reads int
}

func (p *place) Read(context.Context) (Raw, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.reads++
	return p.raw, p.err
}

type object = map[string]any

func text(value any) string { return string(must(json.Marshal(value))) }

func at(minutes int) string {
	return noon.Add(time.Duration(minutes) * time.Minute).Format(time.RFC3339)
}

func runOf(id, uid, keeperPin string, accesses ...object) object {
	return object{"id": id, "uid": uid, "created_by": "alice", "created_at": at(-30), "keeper": 2, "keeper_key": keeperPin, "access": accesses}
}

func accessOf(public string, change object) object {
	a := object{"name": "a", "public_key": public, "role": "use", "created_by": "alice", "created_at": at(-10), "expires_at": at(50)}
	for name, value := range change {
		if a[name] = value; value == nil {
			delete(a, name)
		}
	}
	return a
}

func ended(public string, meta, spec object) []byte {
	m := object{"name": "e", "creationTimestamp": at(-10)}
	s := object{"createdBy": "bob", "endedRun": runC, "publicKey": public, "role": "use", "validMinutes": 60}
	for name, value := range meta {
		m[name] = value
	}
	for name, value := range spec {
		s[name] = value
	}
	return []byte(text(object{"metadata": m, "spec": s}))
}

func rawOf(runs ...object) Raw {
	raw := Raw{Maps: map[string]map[string]string{mapPlace: {memberSince: at(-60), memberReader: `["rita"]`}}}
	for _, run := range runs {
		raw.Maps[mapRun+run["uid"].(string)] = map[string]string{memberRun: text(run)}
	}
	return raw
}

func directory(raw Raw) (*Directory, *place, *time.Time) {
	p, now := &place{raw: raw}, noon
	return NewDirectory(p, func() time.Time { return now }, nil), p, &now
}

func TestAKeyFindsItsRuns(t *testing.T) {
	_, keeper := newKey()
	key, pin := newKey()
	raw := rawOf(runOf(runA, "u1", keeper, accessOf(key, nil), accessOf(key, object{"role": "delete", "name": "b"})))
	raw.Accesses = [][]byte{ended(key, nil, nil), ended(key, nil, object{"endedRun": runB, "createdBy": "rita"})}
	d, _, _ := directory(raw)
	from, there, err := d.Keeper(t.Context(), keeper)
	if err != nil || !there || from != (intake.Keeper{Run: runA, Number: 2}) {
		t.Fatal(from, there, err)
	}
	if _, there, err := d.Keeper(t.Context(), pin); there || err != nil {
		t.Error("the key of a client is a keeper", err)
	}
	if found, _ := d.Accesses(t.Context(), keeper); len(found) != 0 {
		t.Error("the key of a keeper is an access", found)
	}
	var got []string
	for _, a := range must(d.Accesses(t.Context(), pin)) {
		got = append(got, fmt.Sprintf("%s %s %v %v %v %v", a.Run, a.By, a.Use, a.Delete, a.Ended, a.Reader))
	}
	slices.Sort(got)
	want := []string{runA + " alice false true false false", runA + " alice true false false false", runB + " rita true false true true", runC + " bob true false true false"}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Errorf("got  %q\nwant %q", got, want)
	}
	origin, err := d.Origin(t.Context(), runA)
	if err != nil || origin.Creator != "alice" || !origin.Created.Equal(noon.Add(-30*time.Minute)) {
		t.Error(origin, err)
	}
}

// Whatever is missing, old or unreadable gives nobody a right.
func TestTrustNone(t *testing.T) {
	_, keeper := newKey()
	key, pin := newKey()
	good := func() Raw {
		raw := rawOf(runOf(runA, "u1", keeper, accessOf(key, nil)))
		raw.Accesses = [][]byte{ended(key, nil, nil)}
		return raw
	}
	d, _, _ := directory(good())
	if len(must(d.Accesses(t.Context(), pin))) != 2 {
		t.Fatal("the good one does not enter")
	}
	for name, since := range map[string]any{"no place": nil, "no member": object{}, "empty": "", "no time": "yesterday", "the year 1": "0001-01-01T00:00:00Z",
		"another form": "2026-12-24 11:00:00"} {
		raw := good()
		switch since := since.(type) {
		case nil:
			delete(raw.Maps, mapPlace)
		case string:
			raw.Maps[mapPlace][memberSince] = since
		default:
			delete(raw.Maps[mapPlace], memberSince)
		}
		d, _, _ := directory(raw)
		if found, err := d.Accesses(t.Context(), pin); !errors.Is(err, errUnsure) || len(found) != 0 {
			t.Errorf("%s: %v %v", name, found, err)
		}
		if _, err := d.Origin(t.Context(), runA); !intake.IsCode(err, intake.CodeUnavailable) {
			t.Errorf("%s: a run begins: %v", name, err)
		}
		// A run that began goes on: its record must not have a hole.
		if _, there, err := d.Keeper(t.Context(), keeper); !there || err != nil {
			t.Errorf("%s: the keeper was sent away: %v", name, err)
		}
	}
	for name, change := range map[string]object{
		"made before":        {"created_at": at(-61)},
		"no time":            {"created_at": nil},
		"past its end":       {"expires_at": at(0)},
		"no end":             {"expires_at": nil},
		"an end in two days": {"expires_at": at(2880)},
		"nobody made it":     {"created_by": ""},
		"another role":       {"role": "Use"},
		"no key":             {"public_key": "AAAA"},
	} {
		d, _, _ := directory(rawOf(runOf(runA, "u1", keeper, accessOf(key, change))))
		if found, err := d.Accesses(t.Context(), pin); err != nil || len(found) != 0 {
			t.Errorf("%s: %v %v", name, found, err)
		}
	}
	for name, a := range map[string][]byte{
		"made before":       ended(key, object{"creationTimestamp": at(-61)}, nil),
		"past its end":      ended(key, nil, object{"validMinutes": 10}),
		"longer than a day": ended(key, nil, object{"validMinutes": 1441}),
		"no minutes":        ended(key, nil, object{"validMinutes": 0}),
		"being deleted":     ended(key, object{"deletionTimestamp": at(-1)}, nil),
		"a run that lives":  ended(key, nil, object{"endedRun": runA}),
		"of a live run":     ended(key, nil, object{"run": object{"name": "x"}}),
		"no run":            ended(key, nil, object{"endedRun": "../run"}),
		"no JSON":           []byte("{"),
	} {
		raw := rawOf(runOf(runA, "u1", keeper))
		raw.Accesses = [][]byte{a}
		d, _, _ := directory(raw)
		if found, err := d.Accesses(t.Context(), pin); err != nil || len(found) != 0 {
			t.Errorf("ended, %s: %v %v", name, found, err)
		}
	}
	for name, change := range map[string]any{"before the place was trusted": at(-61), "at no time": nil} {
		run := runOf(runA, "u1", keeper, accessOf(key, nil))
		if run["created_at"] = change; change == nil {
			delete(run, "created_at")
		}
		d, _, _ := directory(rawOf(run))
		if _, err := d.Origin(t.Context(), runA); !intake.IsCode(err, intake.CodeRefused) {
			t.Errorf("a run made %s begins: %v", name, err)
		}
		if found, _ := d.Accesses(t.Context(), pin); len(found) != 0 {
			t.Errorf("a run made %s lets somebody in", name)
		}
	}
	if _, err := d.Origin(t.Context(), runB); !intake.IsCode(err, intake.CodeRefused) {
		t.Error("a run that nobody made begins", err)
	}
	raw := good()
	raw.Maps[mapPlace][memberReader] = `["bob"`
	d, _, _ = directory(raw)
	for _, a := range must(d.Accesses(t.Context(), pin)) {
		if a.Reader {
			t.Error("readers that cannot be read made a reader")
		}
	}
}

func TestTwoThatSayTheSame(t *testing.T) {
	_, first := newKey()
	_, second := newKey()
	key, pin := newKey()
	d, _, _ := directory(rawOf(runOf(runA, "u1", first, accessOf(key, nil)), runOf(runA, "u2", second), runOf(runB, "u3", second)))
	if _, there, _ := d.Keeper(t.Context(), first); there {
		t.Error("one of two runs with the same id has a keeper")
	}
	if found, _ := d.Accesses(t.Context(), pin); len(found) != 0 {
		t.Error(found)
	}
	d, _, _ = directory(rawOf(runOf(runA, "u1", first), runOf(runB, "u2", first)))
	if from, there, _ := d.Keeper(t.Context(), first); there {
		t.Error("a key speaks for two runs", from)
	}
	// Mallory puts the key of Alice into an access of her own.
	theft := accessOf(key, object{"created_by": "mallory", "created_at": at(-5), "name": "0", "role": "delete"})
	d, _, _ = directory(rawOf(runOf(runA, "u1", first, theft, accessOf(key, nil))))
	if found := must(d.Accesses(t.Context(), pin)); len(found) != 1 || found[0].By != "alice" || found[0].Delete {
		t.Errorf("%+v", found)
	}
}

func TestTheDigestOfTheRequest(t *testing.T) {
	digest := runkey.DigestOfRequest([]byte("{}"))
	for given, want := range map[string]string{digest: digest, "": "", digest[:50]: "", strings.ToUpper(digest): "", digest + "0": ""} {
		run := runOf(runA, "u1", "")
		run["request_digest"] = given
		d, _, _ := directory(rawOf(run))
		if origin, err := d.Origin(t.Context(), runA); err != nil || origin.Request != want {
			t.Errorf("%q: %q %v", given, origin.Request, err)
		}
	}
}

func TestTheKeeperAndTheFilesOfARun(t *testing.T) {
	_, first := newKey()
	digest := runkey.DigestOfRequest([]byte("x"))
	good := func(id, uid string) object {
		run := runOf(id, uid, first)
		run["keeper_address"], run["files"] = "keeper.somewhere.svc:8443", object{"bytes": 5, "digest": digest}
		return run
	}
	one := must(onlyDirectory(directory(rawOf(good(runA, "u1")))).Runs(t.Context())).Runs[runA]
	if one.KeeperKey != first || one.KeeperAddress != "keeper.somewhere.svc:8443" || one.Upload == nil || *one.Upload != (Upload{5, strings.TrimPrefix(digest, "sha384:")}) {
		t.Errorf("%+v", one)
	}
	// A key that two runs name leads to nobody.
	for id, one := range must(onlyDirectory(directory(rawOf(good(runA, "u1"), good(runB, "u2")))).Runs(t.Context())).Runs {
		if one.KeeperKey != "" || one.KeeperAddress != "" {
			t.Errorf("%s: %+v", id, one)
		}
	}
	for name, change := range map[string]object{"no port": {"keeper_address": "keeper"}, "no key": {"keeper_key": "sha384:ab"}, "no keeper": {"keeper": 0}} {
		run := good(runA, "u1")
		for member, value := range change {
			run[member] = value
		}
		if one := must(onlyDirectory(directory(rawOf(run))).Runs(t.Context())).Runs[runA]; one.KeeperKey != "" || one.KeeperAddress != "" {
			t.Errorf("%s: %+v", name, one)
		}
	}
	for _, files := range []object{{"bytes": 0, "digest": digest}, {"bytes": -1, "digest": digest}, {"bytes": 5}, {"bytes": 5, "digest": digest[7:]}} {
		run := good(runA, "u1")
		run["files"] = files
		if one := must(onlyDirectory(directory(rawOf(run))).Runs(t.Context())).Runs[runA]; one.Upload != nil {
			t.Errorf("%v: %+v", files, one.Upload)
		}
	}
}

func onlyDirectory(d *Directory, _ *place, _ *time.Time) *Directory { return d }

func TestThePictureGetsOld(t *testing.T) {
	_, keeper := newKey()
	key, pin := newKey()
	d, p, now := directory(rawOf(runOf(runA, "u1", keeper, accessOf(key, nil))))
	enters := func() bool {
		found, err := d.Accesses(t.Context(), pin)
		return err == nil && len(found) > 0
	}
	if !enters() || !enters() || p.reads != 1 {
		t.Error("read", p.reads)
	}
	p.raw = rawOf(runOf(runA, "u1", keeper))
	*now = now.Add(fresh + time.Second)
	if enters() {
		t.Error("a key that was taken away still enters after", fresh)
	}
	// One that is new enters at once, and a stranger does not make the core ask all the time.
	*now = now.Add(2 * time.Second)
	p.raw = rawOf(runOf(runA, "u1", keeper, accessOf(key, nil)))
	if !enters() {
		t.Error("a new key waits")
	}
	*now = now.Add(2 * time.Second)
	before := p.reads
	for i := range 50 {
		_, _, _ = d.Keeper(t.Context(), fmt.Sprint("stranger ", i))
	}
	if p.reads > before+1 {
		t.Error("strangers made", p.reads-before, "reads")
	}
	// The place is away: for a minute the last picture holds, and then nobody enters.
	p.err = errors.New("away")
	*now = now.Add(30 * time.Second)
	if !enters() {
		t.Error("a short break shut everybody out")
	}
	*now = now.Add(31 * time.Second)
	if _, err := d.Accesses(t.Context(), pin); !errors.Is(err, ErrUnknown) {
		t.Error("an old picture lets somebody in", err)
	}
	if _, _, err := d.Keeper(t.Context(), keeper); err == nil {
		t.Error("an old picture lets a keeper in")
	}
	if _, err := d.Origin(t.Context(), runA); !intake.IsCode(err, intake.CodeUnavailable) {
		t.Error(err)
	}
	if _, err := d.Runs(t.Context()); err == nil {
		t.Error("nobody knows the runs, and it says that there are none")
	}
}

// api is an API server with one namespace, and with the rights that the chart gives the core.
type api struct {
	t        *testing.T
	mu       sync.Mutex
	maps     map[string]object
	version  int
	list     [][]byte
	forbid   string
	conflict func()
}

func (a *api) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	a.mu.Lock()
	defer a.mu.Unlock()
	const configs, accesses = "/api/v1/namespaces/aviary-system/configmaps", "/apis/aviary.iraven.io/v1alpha1/namespaces/aviary-system/runaccesses"
	fail := func(code int, message string) {
		w.WriteHeader(code)
		_, _ = io.WriteString(w, text(object{"kind": "Status", "message": message}))
	}
	if r.Header.Get("Authorization") != "Bearer the-token" {
		fail(401, "Unauthorized")
		return
	}
	name, one := strings.CutPrefix(r.URL.Path, configs+"/")
	kind := map[bool]string{true: "one ", false: ""}[one] + r.Method
	if a.forbid != "" && strings.Contains(r.URL.Path, a.forbid) {
		fail(403, "configmaps is forbidden")
		return
	}
	var sent object
	if r.Body != nil {
		_ = json.NewDecoder(r.Body).Decode(&sent)
	}
	switch {
	case !one && r.Method == "GET" && (r.URL.Path == configs || r.URL.Path == accesses):
		var items []any
		if r.URL.Path == configs {
			var names []string
			for name := range a.maps {
				names = append(names, name)
			}
			slices.Sort(names)
			for _, name := range names {
				items = append(items, a.maps[name])
			}
		} else {
			for _, item := range a.list {
				items = append(items, json.RawMessage(item))
			}
		}
		// Two on a page.
		from := 0
		_, _ = fmt.Sscan(r.URL.Query().Get("continue"), &from)
		meta := object{}
		if from+2 < len(items) {
			meta["continue"] = fmt.Sprint(from + 2)
		}
		_, _ = io.WriteString(w, text(object{"metadata": meta, "items": items[from:min(from+2, len(items))]}))
	case kind == "one GET":
		if a.maps[name] == nil {
			fail(404, "not found")
			return
		}
		_, _ = io.WriteString(w, text(a.maps[name]))
		if a.conflict != nil {
			a.conflict()
			a.conflict = nil
		}
	case kind == "POST" && r.URL.Path == configs, kind == "one PUT" && name == mapCore:
		meta := sent["metadata"].(object)
		old := a.maps[mapCore]
		if one != (old != nil) || one && old["metadata"].(object)["resourceVersion"] != meta["resourceVersion"] {
			fail(409, "conflict")
			return
		}
		a.version++
		meta["resourceVersion"] = fmt.Sprint(a.version)
		a.maps[meta["name"].(string)] = sent
		_, _ = io.WriteString(w, text(sent))
	default:
		a.t.Errorf("the core asks for what the chart does not allow: %s %s", r.Method, r.URL)
		fail(403, "no")
	}
}

func (a *api) put(name string, data map[string]string) {
	a.maps[name] = object{"metadata": object{"name": name, "resourceVersion": "1"}, "data": data}
}

func newAPI(t *testing.T) (*api, *Kube, string) {
	a := &api{t: t, maps: map[string]object{}, version: 1}
	server := httptest.NewTLSServer(a)
	t.Cleanup(server.Close)
	account := t.TempDir()
	ca := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw})
	must(0, os.WriteFile(filepath.Join(account, "ca.crt"), ca, 0o600))
	must(0, os.WriteFile(filepath.Join(account, "token"), []byte("the-token\n"), 0o600))
	return a, must(NewKube(server.URL, "aviary-system", account)), account
}

func TestTheMarkOnACluster(t *testing.T) {
	a, k, account := newAPI(t)
	ctx := t.Context()
	_, identity := testkeys.New()
	if err := k.Publish(ctx, identity.Keys); err == nil {
		t.Error("the keys stand there before the mark")
	}
	if old, err := k.Load(ctx); old != nil || err != nil {
		t.Fatal(old, err)
	}
	if err := k.Save(ctx, []byte("another"), []byte("x")); !errors.Is(err, core.ErrMarkMoved) {
		t.Error(err)
	}
	must(0, k.Save(ctx, nil, []byte("one")))
	if err := k.Save(ctx, nil, []byte("a second core")); !errors.Is(err, core.ErrMarkMoved) {
		t.Error("a new core took the place of the one that is there", err)
	}
	must(0, k.Publish(ctx, identity.Keys))
	must(0, k.Save(ctx, []byte("one"), []byte("two")))
	if now := must(k.Load(ctx)); string(now) != "two" {
		t.Errorf("%s", now)
	}
	shown := a.maps[mapCore]["data"].(object)[memberKeys].(string)
	if want := `[{"alg":"ML-DSA-87","key_id":"` + identity.Keys[0].ID() + `"},{"alg":"ECDSA-P384-SHA384","key_id":"` + identity.Keys[1].ID() + `"}]`; shown != want {
		t.Errorf("%s\n%s", shown, want)
	}
	// Another core writes between the look and the write.
	a.conflict = func() {
		data := object{memberMark: "three", memberKeys: shown}
		a.maps[mapCore] = object{"metadata": object{"name": mapCore, "resourceVersion": "99"}, "data": data}
	}
	if err := k.Save(ctx, []byte("two"), []byte("mine")); !errors.Is(err, core.ErrMarkMoved) {
		t.Error("the mark of another core was written over", err)
	}
	// Somebody took the mark out. That is no empty place.
	a.put(mapCore, map[string]string{memberKeys: shown})
	if _, err := k.Load(ctx); err == nil {
		t.Error("a mark that was taken out is no mark at all")
	}
	if err := k.Save(ctx, nil, []byte("new")); err == nil {
		t.Error("a core begins where the mark was taken out")
	}
	// No other certificate, no other token, and the missing right by its name.
	a.forbid = "configmaps"
	if _, err := k.Load(ctx); err == nil || !strings.Contains(err.Error(), "lacks a right: GET /api/v1/namespaces/aviary-system/configmaps/core-keys") {
		t.Error(err)
	}
	a.forbid = ""
	must(0, os.WriteFile(filepath.Join(account, "token"), []byte("an-old-token"), 0o600))
	if _, err := k.Load(ctx); err == nil || strings.Contains(err.Error(), "an-old-token") {
		t.Error(err)
	}
	other := httptest.NewTLSServer(a)
	defer other.Close()
	must(0, os.WriteFile(filepath.Join(account, "ca.crt"), []byte("no certificate"), 0o600))
	if _, err := NewKube(other.URL, "aviary-system", account); err == nil {
		t.Error("an API server without a certificate to check")
	}
	if _, err := NewKube("http://127.0.0.1", "aviary-system", t.TempDir()); err == nil {
		t.Error("no account")
	}
}

func TestReadingBothPlaces(t *testing.T) {
	_, keeper := newKey()
	key, pin := newKey()
	raw := rawOf(runOf(runA, "u1", keeper, accessOf(key, nil)), runOf(runB, "u2", ""))
	raw.Accesses = [][]byte{ended(key, nil, nil), ended(key, nil, object{"endedRun": "run_01HZ0000000000000000000003"}), ended(key, nil, object{"endedRun": "run_01HZ0000000000000000000004"})}

	a, k, _ := newAPI(t)
	for name, data := range raw.Maps {
		a.put(name, data)
	}
	a.put("something-else", map[string]string{"x": "y"})
	a.list = raw.Accesses
	folder := t.TempDir()
	write := func(path, content string) {
		must(0, os.MkdirAll(filepath.Dir(filepath.Join(folder, path)), 0o700))
		must(0, os.WriteFile(filepath.Join(folder, path), []byte(content), 0o600))
	}
	for name, data := range raw.Maps {
		for member, content := range data {
			write("configmaps/"+name+"/"+member, content)
		}
	}
	for i, access := range raw.Accesses {
		write(fmt.Sprintf("runaccesses/%d.json", i), string(access))
	}
	for name, source := range map[string]Source{"kube": k, "folder": Folder(folder)} {
		var log bytes.Buffer
		d := NewDirectory(source, func() time.Time { return noon }, slog.New(slog.NewTextHandler(&log, nil)))
		if found := must(d.Accesses(t.Context(), pin)); len(found) != 4 {
			t.Errorf("%s: %+v", name, found)
		}
		if runs := must(d.Runs(t.Context())); len(runs.Runs) != 2 || len(runs.Unread)+len(runs.Twice) != 0 {
			t.Errorf("%s: %+v", name, runs)
		}
		if log.Len() > 0 {
			t.Errorf("%s: %s", name, &log)
		}
	}
	a.forbid = "runaccesses"
	if err := NewDirectory(k, nil, nil).Refresh(t.Context()); err == nil || !strings.Contains(err.Error(), "lacks a right") {
		t.Error(err)
	}
	if err := NewDirectory(Folder(t.TempDir()), nil, nil).Refresh(t.Context()); err == nil {
		t.Error("a folder without anything is a place")
	}
}
