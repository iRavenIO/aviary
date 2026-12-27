package keeper

import (
	"archive/tar"
	"bytes"
	"context"
	"crypto/sha512"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log"
	"slices"
	"strings"
	"testing"
	"testing/iotest"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

// fileGuest takes the files that the keeper puts into the machine, and counts them.
func fileGuest(got *int, onStart func(*guest, link.Start)) *guest {
	return &guest{onStart: onStart, files: func(g *guest, m link.Message, s *link.Stream) {
		switch m := m.(type) {
		case link.Base:
			tell(s, link.Done{})
			return
		case link.Result:
			if m.Form == link.PatchForm {
				tellFiles(s, []link.Entry{aFile(link.PatchName, "a patch")}, "a patch")
			} else {
				tellFiles(s, []link.Entry{aFile("new", "one")}, "one")
			}
			return
		case link.Put:
		default:
			return
		}
		err := link.ReadFiles(s, link.KeeperSide, 1<<20, func(*link.Tree) error { return nil }, func(_ link.Entry, r io.Reader) error {
			_, err := io.Copy(io.Discard, r)
			return err
		})
		if err == nil {
			g.mu.Lock()
			*got++
			g.mu.Unlock()
			tell(s, link.Done{})
		}
	}}
}

// uploadRun is a run that waits for an archive with this content, for the given time.
func uploadRun(t *testing.T, content []byte, wait time.Duration, give func(n int) (io.ReadCloser, error), got *int) *bench {
	t.Helper()
	body := strings.TrimSuffix(request, "}") + fmt.Sprintf(`,"inputs":{"files":{"kind":"archive","bytes":%d,"digest":%q}}}`, len(content), run.DigestOf(content))
	return newBench(t, body, fileGuest(got, stays), func(c *Config) {
		c.Limits.Supply = wait
		// The stand's machine ends with the context of Drive. A test that cancels it leaves the collection of the result
		// without an answer until this limit (run.DefaultLimits: ten minutes).
		c.Limits.Collect = 5 * time.Second
		c.Core.(*standCore).upload = give
	})
}

func whole(b []byte) io.ReadCloser { return io.NopCloser(bytes.NewReader(b)) }

func TestTheFilesOfAClientComeThroughTheCore(t *testing.T) {
	t.Parallel()
	content := packed(t, tar.Header{Name: "a", Typeflag: tar.TypeReg, Size: 3000, Mode: 0o644})
	for name, give := range map[string]func(n int) (io.ReadCloser, error){
		"at once": func(int) (io.ReadCloser, error) { return whole(content), nil },
		"after a while": func(n int) (io.ReadCloser, error) {
			if n < 3 {
				return nil, errors.New("there is no upload")
			}
			return whole(content), nil
		},
		"from a core that starts again in the middle": func(n int) (io.ReadCloser, error) {
			if n == 1 {
				broken := io.MultiReader(bytes.NewReader(content[:len(content)/2]), iotest.ErrReader(errors.New("the connection broke")))
				return io.NopCloser(broken), nil
			}
			return whole(content), nil
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			got := 0
			b := uploadRun(t, content, time.Minute, give, &got)
			b.until(run.Running)
			eventually(t, "the upload to be taken away", func() bool {
				b.core.mu.Lock()
				defer b.core.mu.Unlock()
				return b.core.dropped == 1
			})
			b.g.mu.Lock()
			if got != 1 {
				t.Errorf("the machine got the files %d times", got)
			}
			b.g.mu.Unlock()
			if !slices.ContainsFunc(b.core.records(), func(l logged) bool {
				return l.Kind == "file" && l.Attrs["via"] == "upload" && l.Attrs["digest"] == run.DigestOf(content)
			}) {
				t.Errorf("the log has no record of the files: %s", b.core.text())
			}
			b.cancel()
			b.over()
		})
	}
}

// Who sent the files is in their record.
func TestTheRecordOfTheFilesNamesTheSender(t *testing.T) {
	t.Parallel()
	content := packed(t, tar.Header{Name: "a", Typeflag: tar.TypeReg, Size: 3000, Mode: 0o644})
	got := 0
	b := uploadRun(t, content, time.Minute, func(int) (io.ReadCloser, error) {
		return sentBy(t, content, record.Actor{Kind: "person", ID: "ann", VouchedBy: "cluster"}), nil
	}, &got)
	b.until(run.Running)
	b.cancel()
	b.over()
	if !slices.ContainsFunc(b.core.records(), func(l logged) bool { return l.Kind == "file" && l.Actor == "person:ann" }) {
		t.Errorf("the record of the files does not name the sender: %s", b.core.text())
	}
}

// What is not the declared upload never reaches the machine, and a run does not wait for ever. The stand-in core does
// not look at what it gives, so only the keeper's own look is left here.
func TestFilesThatDoNotArrive(t *testing.T) {
	t.Parallel()
	content := packed(t, tar.Header{Name: "a", Typeflag: tar.TypeReg, Size: 3000, Mode: 0o644})
	other := slices.Clone(content)
	other[len(other)-1]++
	for name, sent := range map[string][]byte{
		"never sent": nil, "another content": other, "too short": content[:len(content)-1], "too long": append(slices.Clone(content), 'x'),
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			got := 0
			var give func(int) (io.ReadCloser, error)
			if sent != nil {
				give = func(int) (io.ReadCloser, error) { return whole(sent), nil }
			}
			b := uploadRun(t, content, 2*time.Second, give, &got)
			b.over()
			if b.run.State != run.Failed || b.run.End.Reason != run.EndNotSupplied || b.run.Failure == nil || !strings.Contains(b.run.Failure.Message, "files did not arrive") {
				t.Errorf("%s %+v %+v", b.run.State, b.run.End, b.run.Failure)
			}
			b.g.mu.Lock()
			defer b.g.mu.Unlock()
			if got != 0 || b.g.start != nil {
				t.Errorf("the machine got files %d times, and the program %v", got, b.g.start)
			}
		})
	}
}

// uploadBehind is a core that has one upload, with who sent it.
type uploadBehind struct {
	behind
	content []byte
	by      record.Actor
}

func (u uploadBehind) OpenFile(_ context.Context, _ intake.Keeper, kind, name string) (intake.File, io.ReadCloser, error) {
	sum := sha512.Sum384(u.content)
	return intake.File{Kind: kind, Name: name, Size: int64(len(u.content)), SHA384: hex.EncodeToString(sum[:]), By: u.by}, whole(u.content), nil
}

// sentBy gets the content through the real server and client of the core, so that the sender comes the real way.
func sentBy(t *testing.T, content []byte, by record.Actor) io.ReadCloser {
	t.Helper()
	identity, _, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	prover, fingerprint := newProver(t)
	server := intake.NewServer(uploadBehind{behind{&standCore{}}, content, by}, prover, func(_ context.Context, got string) (intake.Keeper, bool, error) {
		return intake.Keeper{Run: "run_01ARYZ6S410000000000000000", Number: 1}, got == session.PinOf(identity.Leaf), nil
	}, log.New(io.Discard, "", 0))
	ln := listen(t)
	go func() { _ = server.ServeTLS(ln, "", "") }()
	t.Cleanup(func() { _ = server.Close() })
	client := intake.NewClient(ln.Addr().String(), identity, fingerprint)
	t.Cleanup(client.Close)
	out, err := client.OpenUpload(context.Background(), "files", int64(len(content)), run.DigestOf(content))
	if err != nil {
		t.Error(err)
		return whole(nil)
	}
	return out
}
