package together

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"os/exec"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/cluster"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
)

// theCore is the program aviary-core with its keys, its volume and a folder in place of the cluster.
type theCore struct {
	t                    *testing.T
	folder               string
	all                  []*process
	now                  *process
	address, fingerprint string
	calls                string // for clients of the run API
	person               tls.Certificate
	public               []string // the keys of the accesses, in base64
	keeper               *x509.Certificate
	number               int
	within               []string // what starts it, for another network
}

func newCore(t *testing.T, within ...string) *theCore {
	t.Helper()
	c := &theCore{t: t, folder: t.TempDir(), within: within}
	for _, f := range []string{"keys", "data", "place/configmaps/place"} {
		write(t, c.folder+"/"+f+"/.made", nil)
		must[[]byte](t)(exec.Command("rm", c.folder+"/"+f+"/.made").Output())
	}
	out := must[[]byte](t)(exec.Command(program(t, "aviary-core"), "make-keys", c.folder+"/keys").CombinedOutput())
	c.fingerprint = strings.TrimSpace(string(out)[strings.LastIndex(strings.TrimSpace(string(out)), " ")+1:])
	write(t, c.folder+"/place/configmaps/place/trusted_since", []byte(time.Now().Add(-time.Hour).UTC().Format(time.RFC3339)))
	file := must[[]byte](t)(exec.Command(program(t, "aviary-core"), "identity", c.folder+"/keys").Output())
	write(t, c.folder+"/identity.json", file)
	c.person = must[tls.Certificate](t)(session.NewKey())
	c.public = []string{base64.StdEncoding.EncodeToString(c.person.Leaf.RawSubjectPublicKeyInfo)}
	c.address, c.calls = free(t), free(t)
	c.start()
	return c
}

func (c *theCore) start() {
	c.t.Helper()
	health := free(c.t)
	line := append(slices.Clone(c.within), program(c.t, "aviary-core"), "--data", c.folder+"/data", "--keys", c.folder+"/keys",
		"--place-folder", c.folder+"/place", "--listen-records", c.address, "--listen-calls", c.calls, "--listen-health", health, "--reserve", "65536")
	c.now = start(c.t, "aviary-core", exec.Command(line[0], line[1:]...))
	c.all = append(c.all, c.now)
	eventually(c.t, "a core that works", func() bool { return strings.Contains(c.now.log.String(), "the core works") })
}

// knows tells the core of the run and of its keeper, as the operator does.
func (c *theCore) knows(number int, leaf *x509.Certificate) {
	c.t.Helper()
	c.number, c.keeper = number, leaf
	from := time.Now().Add(-time.Minute).UTC()
	access := []any{}
	for i, public := range c.public {
		access = append(access, map[string]any{"name": fmt.Sprint("a", i), "public_key": public, "role": "use",
			"created_by": "alice", "created_at": from.Format(time.RFC3339), "expires_at": from.Add(time.Hour).Format(time.RFC3339)})
	}
	write(c.t, c.folder+"/place/configmaps/run-u1/run.json", asJSON(c.t, map[string]any{"id": runID, "uid": "u1", "created_by": "alice",
		"created_at": from.Format(time.RFC3339), "keeper": number, "keeper_key": session.PinOf(leaf), "access": access}))
}

// lets gives one more key an access to the run.
func (c *theCore) lets(public string) {
	c.t.Helper()
	c.public = append(c.public, public)
	c.knows(c.number, c.keeper)
}

func TestTheCoreIsKilledInTheMiddle(t *testing.T) {
	t.Parallel()
	c := newCore(t)
	own, err := session.NewKey()
	if err != nil {
		t.Fatal(err)
	}
	c.knows(1, own.Leaf)

	// This end of the wire is the test, so that it knows each record and when it was sent.
	const events = 600
	items := []intake.Item{{Kind: intake.ItemStart, Actor: record.Actor{Kind: "person", ID: "alice", VouchedBy: "cluster"}, Start: record.Start{HeartbeatSeconds: 60, NoPolicy: true}}}
	for i := range events {
		items = append(items, intake.Item{Kind: intake.ItemEvent, Event: record.Event{
			Ts: time.Now().UnixMicro(), Kind: "system", Origin: "host.vm", Trust: "host", Outcome: "ok", Summary: fmt.Sprintf("Event %d of the test", i),
		}})
	}
	items = append(items, intake.Item{Kind: intake.ItemEnd, End: record.End{State: "completed"}})

	spool := strings.Repeat("ab", 16)
	ctx, stop := context.WithTimeout(context.Background(), 4*time.Minute)
	defer stop()
	var known, kills int64
	halfway := make(chan bool)
	killed := c.now // taken here: the loop below writes c.now when it starts the next one
	go func() {     // the kill comes while batches are on their way
		<-halfway
		_ = killed.cmd.Process.Signal(syscall.SIGKILL)
	}()
	for int(known) < len(items) {
		wire := intake.NewClient(c.address, own, c.fingerprint)
		w, err := wire.Hello(ctx, intake.Hello{Spool: spool, Acknowledged: known})
		if err == nil && w.Position < known {
			t.Fatalf("the core confirmed %d and has %d", known, w.Position)
		}
		for err == nil {
			known = w.Position
			var taken intake.Taken
			first := w.Position + 1
			if int(first) > len(items) {
				break
			}
			taken, err = wire.Send(ctx, intake.Batch{Spool: spool, First: first, Items: items[first-1 : min(int(first)+9, len(items))]})
			if err == nil {
				w.Position = taken.Position
			}
			if known > events/2 && kills == 0 {
				kills++
				close(halfway)
			}
		}
		wire.Close()
		if err == nil {
			break
		}
		if ctx.Err() != nil {
			t.Fatal(err)
		}
		select {
		case <-c.now.done:
			c.start()
		case <-time.After(200 * time.Millisecond): // it does not know the keeper yet, or is on its way down
		}
	}
	if kills != 1 || len(c.all) != 2 {
		t.Fatalf("%d kills, %d cores", kills, len(c.all))
	}
	c.stop()

	export := c.export(false)
	seen := map[string]int{}
	for l := range strings.Lines(string(export)) {
		_, rest, is := strings.Cut(l, `"summary":"Event `)
		if n, _, _ := strings.Cut(rest, " "); is {
			seen[n]++
		}
	}
	for i := range events {
		if n := seen[fmt.Sprint(i)]; n != 1 {
			t.Errorf("event %d is there %d times", i, n)
		}
	}

	c.good(export)
	wrong := []byte(strings.Replace(string(export), "Event 7 of", "Event 8 of", 1))
	if _, good, _ := c.reader().Verify(wrong, runID); good {
		t.Error("a log that was changed is good")
	}
	c.clean()
}

// reader is a client that has pinned the fingerprint that make-keys printed.
func (c *theCore) reader() *client.Client {
	c.t.Helper()
	place := client.Place{Server: "https://core.invalid", Fingerprint: c.fingerprint, IdentityFile: c.folder + "/identity.json"}
	return must[*client.Client](c.t)(place.Open())
}

// good says that a client finds the log whole and sealed to its end.
func (c *theCore) good(export []byte) {
	c.t.Helper()
	if v, good, err := c.reader().Verify(export, runID); err != nil || !good || v.Faults != nil || v.SealedThrough == nil || int(*v.SealedThrough) != v.Records {
		c.t.Errorf("the client says %+v, %v, %v", v, good, err)
	}
}

// endless says that a client finds one fault only in the log of a run: that it has no end.
func (c *theCore) endless(export []byte) {
	c.t.Helper()
	if v, _, err := c.reader().Verify(export, runID); err != nil || len(v.Faults) != 1 || v.Faults[0].Kind != "not-ended" || v.Records == 0 {
		c.t.Errorf("the client says %+v, %v", v, err)
	}
}

// clean says that no key of the core is anywhere but in its folder.
func (c *theCore) clean() {
	c.t.Helper()
	secrets := map[string][]string{}
	for _, name := range []string{"ml-dsa-87", "ecdsa-p384", "store-key"} {
		raw := []byte(read(c.t, c.folder+"/keys/"+name))
		secrets[name] = []string{string(raw), hex.EncodeToString(raw), base64.StdEncoding.EncodeToString(raw)}
	}
	nowhere(c.t, secrets, []string{c.folder}, c.all, c.folder+"/keys")
}

func (c *theCore) stop() {
	c.t.Helper()
	c.now.signal(syscall.SIGTERM)
	if code := c.now.ends(); code != 0 {
		c.t.Errorf("the core ended with %d", code)
	}
}

// log gives the records of the run, after a client has found the whole log good.
func (c *theCore) log() (all []entry) {
	c.t.Helper()
	export := c.export(false)
	c.good(export)
	for l := range strings.Lines(string(export)) {
		var r entry
		if err := json.Unmarshal([]byte(l), &r); err != nil {
			c.t.Fatal(err)
		}
		if r.Seq == 0 {
			continue // the head of the file, a seal
		}
		if r.Seq != len(all)+1 {
			c.t.Fatalf("the record after %d is %d", len(all), r.Seq)
		}
		if r.Kind == "alert" {
			c.t.Errorf("an alert: %s %v", r.Summary, r.Attrs)
		}
		all = append(all, r)
	}
	if len(all) == 0 || all[0].Attrs["marker"] != "start" {
		c.t.Errorf("the log does not begin with a start: %+v", all)
	}
	return all
}

// results gives the files that a run left in the core.
func (c *theCore) results() map[string][]byte {
	c.t.Helper()
	o := c.open()
	defer func() { _ = o.Close() }()
	all := map[string][]byte{}
	for _, f := range must[[]intake.File](c.t)(o.List(context.Background(), runID)) {
		_, r, err := o.Open(context.Background(), runID, f.Kind, f.Name)
		if err != nil {
			c.t.Fatal(err)
		}
		all[f.Kind+"/"+f.Name] = must[[]byte](c.t)(io.ReadAll(r))
		_ = r.Close()
	}
	return all
}

func (c *theCore) open() *core.Core {
	c.t.Helper()
	place, keys := cluster.Folder(c.folder+"/place"), core.FileKeys(c.folder+"/keys")
	var o *core.Core
	var err error
	// A program that this one starts holds our open files, and with them the lock of a volume just closed, until it runs.
	eventually(c.t, "the volume is free", func() bool {
		o, err = core.Open(context.Background(), core.Options{Dir: c.folder + "/data", Keys: keys, StoreKey: keys, Marks: place, Reserve: 65536})
		return !errors.Is(err, core.ErrInUse)
	})
	return must[*core.Core](c.t)(o, err)
}

// ask runs aviary-run against the core that works, and gives its output and status. The program has no session of its
// own yet, so a relay gives it one: it has a key with an access, and changes nothing.
func (c *theCore) ask(args ...string) (string, int) {
	c.t.Helper()
	run := c.command(args...)
	out, err := run.CombinedOutput()
	if run.ProcessState == nil {
		c.t.Fatal(err)
	}
	return string(out), run.ProcessState.ExitCode()
}

// command is `aviary-run` with its place.
func (c *theCore) command(args ...string) *exec.Cmd {
	c.t.Helper()
	run := exec.Command(program(c.t, "aviary-run"), args...)
	run.Env = append(os.Environ(), "AVIARY_PLACE="+c.place(""))
	return run
}

// place writes the file of a place for a client: a relay to the core, which lasts as long as the test. creator is the name under
// which the client creates runs.
func (c *theCore) place(creator string) string {
	c.t.Helper()
	relay := httptest.NewTLSServer(&httputil.ReverseProxy{
		Transport: session.Client{Own: c.person, Fingerprint: c.fingerprint}.Transport(new(net.Dialer).DialContext, 4),
		Rewrite: func(r *httputil.ProxyRequest) {
			r.SetURL(&url.URL{Scheme: "https", Host: c.calls})
			r.Out.URL.Path = strings.TrimPrefix(r.In.URL.Path, "/v1alpha1")
		},
	})
	c.t.Cleanup(relay.Close)
	write(c.t, c.folder+"/ca.pem", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: relay.Certificate().Raw}))
	write(c.t, c.folder+"/client.json", asJSON(c.t, map[string]string{"server": relay.URL, "ca_file": "ca.pem", "fingerprint": c.fingerprint, "identity_file": "identity.json", "created_by": creator}))
	return c.folder + "/client.json"
}

// export opens the volume of the core that has ended. With live it takes also a run that has no end.
func (c *theCore) export(live bool) []byte {
	c.t.Helper()
	ctx := context.Background()
	o := c.open()
	defer func() { _ = o.Close() }()
	e, err := o.Export(ctx, runID, live)
	if err != nil {
		c.t.Fatal(err)
	}
	defer func() { _ = e.Close() }()
	return must[[]byte](c.t)(io.ReadAll(e))
}
