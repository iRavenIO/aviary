package run

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"
)

const plainBody = `{"program":{"kind":"command","argv":["true"]},"interaction":"none","life":"task"}`

func with(members string) string { return strings.TrimSuffix(plainBody, "}") + "," + members + "}" }

func testPlace() Place {
	vm := "vm"
	return Place{
		Levels: []string{"vm"}, DefaultLevel: &vm, Images: []PlaceImage{{Name: "base"}},
		Lives: []string{"task", "session"}, Interactions: []string{"none", "terminal"},
		Sizes:    Sizes{MaxCPUs: 4, MaxMemory: "8 GB"},
		Features: map[string]Offer{"clone": {Offered: false, Reason: "no"}, "resume": {Offered: true}, "push": {Offered: true}, "notify": {Offered: true}},
		Limits:   PlaceLimits{ArchiveBytes: 1000, IdleMinutes: 30},
	}
}

func TestParseRequestRefuses(t *testing.T) {
	digest := DigestOf(nil)
	for name, c := range map[string]struct {
		body string
		code Code
	}{
		"not JSON":                {`{`, InvalidRequest},
		"something behind it":     {plainBody + `{}`, InvalidRequest},
		"not UTF-8":               {with("\"title\":\"\xff\""), InvalidRequest},
		"a member twice":          {with(`"life":"session"`), InvalidRequest},
		"a member twice, inside":  {strings.Replace(plainBody, `"kind":"command"`, `"kind":"agent","kind":"command"`, 1), InvalidRequest},
		"an unknown member":       {with(`"privileged":true`), InvalidRequest},
		"another case":            {with(`"Level":"container"`), InvalidRequest},
		"no program":              {`{"interaction":"none","life":"task"}`, InvalidRequest},
		"no arguments":            {strings.Replace(plainBody, `["true"]`, `[]`, 1), InvalidRequest},
		"a zero in an argument":   {strings.Replace(plainBody, `"true"`, `"a\u0000b"`, 1), InvalidRequest},
		"a folder with ..":        {strings.Replace(plainBody, `"argv"`, `"cwd":"/workspace/../etc","argv"`, 1), InvalidRequest},
		"a relative folder":       {strings.Replace(plainBody, `"argv"`, `"cwd":"etc","argv"`, 1), InvalidRequest},
		"a prompt for a command":  {with(`"inputs":{"prompt":{"bytes":1,"digest":"` + digest + `"}}`), InvalidRequest},
		"an idle time for a task": {with(`"idle_minutes":5`), InvalidRequest},
		"a level nobody has":      {with(`"level":"none"`), InvalidRequest},
		"a pattern of hosts":      {with(`"secrets":[{"name":"a","use":{"hosts":["*.example.com"],"header":"x"}}]`), InvalidRequest},
		"a header with a line":    {with(`"secrets":[{"name":"a","use":{"hosts":["example.com"],"header":"x","format":"{secret}\r\nx: y"}}]`), InvalidRequest},
		"a secret with a value":   {with(`"secrets":[{"name":"a","value":"v","use":{"hosts":["example.com"],"header":"x"}}]`), InvalidRequest},
		"a clone with a password": {with(`"inputs":{"files":{"kind":"git","url":"https://u:p@example.com/r"}}`), InvalidRequest},
		"a commit cut short":      {with(git(`"commit":"abc123"`)), InvalidRequest},
		"a commit in capitals":    {with(git(`"commit":"` + strings.Repeat("AB", 20) + `"`)), InvalidRequest},
		"a depth of nothing":      {with(git(`"depth":0`)), InvalidRequest},
		"a pattern with a line":   {with(git(`"exclude":["a\nb"]`)), InvalidRequest},
		"a commit of an archive":  {with(`"inputs":{"files":{"kind":"archive","bytes":1,"digest":"` + digest + `","commit":"` + strings.Repeat("ab", 20) + `"}}`), InvalidRequest},
		"a fraction of a minute":  {strings.Replace(with(`"idle_minutes":5.5`), `"task"`, `"session"`, 1), InvalidRequest},
		"nested too deep":         {with(`"settings":{"a.b":` + strings.Repeat("[", 40) + strings.Repeat("]", 40) + `}`), InvalidRequest},
		"a policy that is other":  {with(`"policy":{"document":"x","sha384":"` + digest + `"}`), DigestMismatch},
		"too large":               {with(`"title":"` + strings.Repeat("a", MaxRequestBytes) + `"`), TooLarge},
	} {
		_, _, err := ParseRequest([]byte(c.body))
		var e *Error
		if !errors.As(err, &e) || e.Code != c.code {
			t.Errorf("%s: %v", name, err)
			continue
		}
		if m, _ := e.Details["member"].(string); strings.Contains(m+e.Message, "privileged") {
			t.Errorf("%s: the answer repeats the caller's text: %v", name, e)
		}
	}
	if _, _, err := ParseRequest([]byte(plainBody)); err != nil {
		t.Error(err)
	}
}

// git is the member inputs with a clone that has more members.
func git(more string) string {
	return `"inputs":{"files":{"kind":"git","url":"https://git.example.com/r",` + more + `}}`
}

func TestAPinnedClone(t *testing.T) {
	for _, commit := range []string{strings.Repeat("ab", 20), strings.Repeat("0", 64)} {
		r, _, err := ParseRequest([]byte(with(git(`"commit":"` + commit + `","depth":1,"exclude":["*.pem"]`))))
		if err != nil {
			t.Fatal(err)
		}
		if f := r.Inputs.Files; f.Commit != commit || f.Depth != 1 || len(f.Exclude) != 1 {
			t.Errorf("%+v", f)
		}
	}
}

func TestDigestIsOverTheContent(t *testing.T) {
	_, a, err := ParseRequest([]byte(with(`"labels":{"a":"1","b":"2"}`)))
	if err != nil {
		t.Fatal(err)
	}
	_, b, err := ParseRequest([]byte(` {"labels":{"b":"2", "a":"1"}, "life":"task","interaction":"none","program":{"argv":["true"],"kind":"command"}}`))
	if err != nil {
		t.Fatal(err)
	}
	if a != b {
		t.Error("another order gives another digest")
	}
	_, c, err := ParseRequest([]byte(with(`"labels":{"a":"1","b":"3"}`)))
	if err != nil {
		t.Fatal(err)
	}
	if a == c {
		t.Error("another content gives the same digest")
	}
}

func TestCheckOfferRefusesByName(t *testing.T) {
	for member, body := range map[string]string{
		"notify":               with(`"notify":{"url":"https://example.com"}`),
		"network_rules":        with(`"network_rules":[]`),
		"results.push":         with(`"results":{"push":{"branch":"b"}}`),
		"inputs.files":         with(`"inputs":{"files":{"kind":"git","url":"https://example.com/r"}}`),
		"level":                with(`"level":"container"`),
		"image":                with(`"image":"other"`),
		"program.agent":        `{"program":{"kind":"agent","agent":"x"},"interaction":"terminal","life":"task"}`,
		"settings":             with(`"settings":{"run.agent.model":"m"}`),
		"settings.run.vm.cpus": with(`"settings":{"run.vm.cpus":5}`),
		"settings.run.vm.memory": with(
			`"settings":{"run.vm.memory":"99999999999999999999 GB"}`),
	} {
		r, _, err := ParseRequest([]byte(body))
		if err != nil {
			t.Fatalf("%s: %v", member, err)
		}
		var e *Error
		if err := CheckOffer(r, testPlace()); !errors.As(err, &e) || e.Code != NotOffered || e.Details["member"] != member {
			t.Errorf("%s: %v", member, err)
		}
	}
	r, _, err := ParseRequest([]byte(with(`"settings":{"run.vm.cpus":4,"run.vm.memory":"8192 MB"}`)))
	if err != nil {
		t.Fatal(err)
	}
	if err := CheckOffer(r, testPlace()); err != nil {
		t.Error(err)
	}
	none := testPlace()
	none.DefaultLevel, none.Levels = nil, []string{"container"}
	if err := CheckOffer(r, none); !errors.Is(err, &Error{Code: NotOffered}) {
		t.Errorf("a run without a level got a lower one: %v", err)
	}
}

type clockAt struct {
	SystemClock
	at time.Time
}

func (c *clockAt) Now() time.Time { return c.at }

func TestCreateTwice(t *testing.T) {
	ctx := context.Background()
	clock := &clockAt{at: time.UnixMilli(1_766_000_000_123)}
	place := testPlace()
	c := Creator{Runs: &MemoryRuns{}, Clock: clock, Place: func() Place { return place }}
	ann, bob := Actor{Kind: "person", ID: "ann", VouchedBy: "cluster"}, Actor{Kind: "person", ID: "bob", VouchedBy: "cluster"}
	const key = "0123456789abcdef"

	var wg sync.WaitGroup
	ids := make([]string, 20)
	replays := make([]bool, len(ids))
	for i := range ids {
		wg.Go(func() {
			r, replay, err := c.Create(ctx, ann, key, []byte(plainBody))
			if err != nil {
				t.Error(err)
			}
			ids[i], replays[i] = r.ID, replay
		})
	}
	wg.Wait()
	made := 0
	for i := range ids {
		if ids[i] != ids[0] {
			t.Error("one key made two runs")
		}
		if !replays[i] {
			made++
		}
	}
	if made != 1 {
		t.Errorf("%d calls made a run", made)
	}
	if v := (any)(ids[0]); validate("RunId", v) != nil {
		t.Errorf("the id %s does not have its form", ids[0])
	}

	if _, _, err := c.Create(ctx, ann, key, []byte(with(`"title":"other"`))); !errors.Is(err, &Error{Code: IdempotencyConflict}) {
		t.Errorf("another content with the same key: %v", err)
	}
	if r, replay, err := c.Create(ctx, bob, key, []byte(plainBody)); err != nil || replay || r.ID == ids[0] {
		t.Errorf("another caller found the run of the first: %v %v", replay, err)
	}
	// Two callers whose names together look alike.
	x, y := Actor{Kind: "key", ID: "a", VouchedBy: "odin", VoucherID: "b"}, Actor{Kind: "key", ID: "", VouchedBy: "odin", VoucherID: "ba"}
	if claimKey(x, key) == claimKey(y, key) || claimKey(ann, key+"x") == claimKey(ann, key) {
		t.Error("two callers share a claim")
	}

	// The place offers less now. A repeat still gets the first answer.
	place.Lives = nil
	if r, replay, err := c.Create(ctx, ann, key, []byte(plainBody)); err != nil || !replay || r.ID != ids[0] {
		t.Errorf("a repeat after a change of the place: %v %v", replay, err)
	}
	if _, _, err := c.Create(ctx, ann, key+"2", []byte(plainBody)); !errors.Is(err, &Error{Code: NotOffered}) {
		t.Error(err)
	}
	place = testPlace()

	clock.at = clock.at.Add(KeepKeys - time.Second)
	if _, replay, err := c.Create(ctx, ann, key, []byte(plainBody)); err != nil || !replay {
		t.Errorf("a late repeat started a second run: %v", err)
	}
	clock.at = clock.at.Add(time.Second)
	if _, replay, err := c.Create(ctx, ann, key, []byte(plainBody)); err != nil || replay {
		t.Errorf("a key is kept for ever: %v", err)
	}
	for _, bad := range []string{"", "short", key + "\n", strings.Repeat("a", 129)} {
		if _, _, err := c.Create(ctx, ann, bad, []byte(plainBody)); !errors.Is(err, &Error{Code: InvalidRequest}) {
			t.Errorf("the key %q: %v", bad, err)
		}
	}
}

func TestIDs(t *testing.T) {
	c := Creator{Random: bytes.NewReader(bytes.Repeat([]byte{0xff}, 10))}
	id, err := c.newID(time.UnixMilli(1<<48 - 1))
	if err != nil || id != "run_7ZZZZZZZZZZZZZZZZZZZZZZZZZ" {
		t.Errorf("%s %v", id, err)
	}
	// The example of the ULID specification: 1469918176385 is 01ARYZ6S41.
	c.Random = bytes.NewReader(make([]byte, 10))
	if id, _ := c.newID(time.UnixMilli(1469918176385)); id != "run_01ARYZ6S410000000000000000" {
		t.Error(id)
	}
	if _, err := c.newID(time.Now()); err == nil {
		t.Error("an id without random numbers")
	}
}

func FuzzParseRequest(f *testing.F) {
	f.Add([]byte(plainBody))
	f.Add([]byte(with(`"settings":{"run.maxMinutes":30},"labels":{"a":"b"}`)))
	f.Fuzz(func(t *testing.T, b []byte) {
		r, digest, err := ParseRequest(b)
		if err != nil {
			return
		}
		_ = CheckOffer(r, testPlace())
		v, err := parseStrict(b)
		if err != nil {
			t.Fatal(err)
		}
		if _, again, err := ParseRequest(canonical(v)); err != nil || again != digest {
			t.Fatal(fmt.Sprint("the canonical form reads as another request: ", err))
		}
	})
}
