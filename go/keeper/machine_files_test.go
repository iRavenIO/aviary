package keeper

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha512"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// filesGuest is a guest that answers each request about files with answer. It keeps the ids of the requests.
type filesGuest struct {
	*machineFiles
	ids chan string
}

func newFilesGuest(t *testing.T, change func(*run.Limits), answer func(link.Message, *link.Stream)) *filesGuest {
	t.Helper()
	keeperCert, keeperPin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	guestCert, guestPin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	k, err := link.Keeper(link.Config{Identity: keeperCert, Peer: guestPin})
	if err != nil {
		t.Fatal(err)
	}
	g, err := link.Guest(link.Config{Identity: guestCert, Peer: keeperPin}, func(context.Context) (net.Conn, error) {
		a, b := net.Pipe()
		go func() { _ = k.Attach(b) }()
		return a, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	ids, over := make(chan string, 100), make(chan struct{})
	go func() {
		defer close(over)
		for {
			s, err := g.Accept(context.Background(), link.Main)
			if err != nil {
				return
			}
			m, err := link.ReadMessage(s, link.FilesChannel, link.KeeperSide)
			if err != nil {
				continue // given up before it was read
			}
			ids <- s.Label()
			answer(m, s)
		}
	}()
	t.Cleanup(func() { _, _ = k.Close(), g.Close(); <-over })
	limits := run.DefaultLimits()
	limits.Start, limits.Collect = time.Minute, time.Minute
	if change != nil {
		change(&limits)
	}
	f := newMachineFiles(k, t.TempDir(), limits, 1<<20)
	t.Cleanup(func() {
		if left, err := os.ReadDir(f.dir); err != nil || len(left) != 0 {
			t.Errorf("something is left in the folder: %v, %v", left, err)
		}
	})
	return &filesGuest{f, ids}
}

func tell(s *link.Stream, all ...link.Message) {
	for _, m := range all {
		_ = link.WriteMessage(s, m) // fails when the keeper gave up
	}
	_ = s.CloseWrite()
}

// tellFiles answers with a list and the bytes of its files.
func tellFiles(s *link.Stream, list []link.Entry, contents string) {
	sum := sha512.Sum384([]byte(contents))
	all := []link.Message{link.Entries{Entries: list}}
	if contents != "" {
		all = append(all, link.Data{Bytes: []byte(contents)})
	}
	tell(s, append(all, link.End{Digest: hex.EncodeToString(sum[:])})...)
}

func aFile(path, content string) link.Entry {
	return link.Entry{Path: path, Kind: link.FileEntry, Size: int64(len(content))}
}

func packed(t *testing.T, all ...tar.Header) []byte {
	t.Helper()
	var b bytes.Buffer
	z := gzip.NewWriter(&b)
	w := tar.NewWriter(z)
	for _, h := range all {
		if err := w.WriteHeader(&h); err != nil {
			t.Fatal(err)
		}
		if _, err := w.Write(bytes.Repeat([]byte("x"), int(h.Size))); err != nil {
			t.Fatal(err)
		}
	}
	if err := errors.Join(w.Close(), z.Close()); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

// read lists an archive: a name, and the content or the target.
func read(t *testing.T, b []byte) string {
	t.Helper()
	z, err := gzip.NewReader(bytes.NewReader(b))
	if err != nil {
		t.Fatal(err)
	}
	var all []string
	for r := tar.NewReader(z); ; {
		h, err := r.Next()
		if errors.Is(err, io.EOF) {
			return strings.Join(all, " ")
		}
		if err != nil {
			t.Fatal(err)
		}
		c, _ := io.ReadAll(r)
		all = append(all, h.Name+"="+string(c)+h.Linkname)
	}
}

func TestAnUploadGoesIntoTheMachine(t *testing.T) {
	got := map[string]string{}
	g := newFilesGuest(t, nil, func(m link.Message, s *link.Stream) {
		if p, is := m.(link.Put); !is || p.Path != DefaultDir {
			t.Errorf("%#v", m)
		}
		if err := link.ReadFiles(s, link.KeeperSide, 0, func(*link.Tree) error { return nil }, func(e link.Entry, r io.Reader) error {
			b, err := io.ReadAll(r)
			got[e.Path] = string(b)
			return err
		}); err != nil {
			t.Error(err)
		}
		tell(s, link.Done{})
	})
	b := packed(t, tar.Header{Name: "d/", Typeflag: tar.TypeDir}, tar.Header{Name: "d/a", Typeflag: tar.TypeReg, Size: 3}, tar.Header{Name: "b", Typeflag: tar.TypeReg, Size: 1})
	r, err := g.Put(context.Background(), bytes.NewReader(b))
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got["d/a"] != "xxx" || got["b"] != "x" {
		t.Errorf("%v", got)
	}
	want := map[string]any{"act": "move", "direction": "in", "via": "upload", "path": DefaultDir, "files": int64(2), "bytes": int64(4), "digest": run.DigestOf(b)}
	if r.Kind != "file" || fmt.Sprint(r.Attrs) != fmt.Sprint(want) {
		t.Errorf("%+v", r)
	}
}

// Nothing of a hostile archive reaches the machine, not even its first file.
func TestAHostileUploadStopsInTheKeeper(t *testing.T) {
	g := newFilesGuest(t, nil, func(m link.Message, s *link.Stream) {
		t.Errorf("the machine was asked: %#v", m)
		tell(s, link.Done{})
	})
	first := tar.Header{Name: "a", Typeflag: tar.TypeReg, Size: 1}
	for name, c := range map[string]struct {
		b    []byte
		code run.Code
	}{
		"a name that climbs":    {packed(t, first, tar.Header{Name: "../b", Typeflag: tar.TypeReg}), run.InvalidRequest},
		"a link that leads out": {packed(t, first, tar.Header{Name: "l", Typeflag: tar.TypeSymlink, Linkname: "/etc"}), run.InvalidRequest},
		"a device":              {packed(t, first, tar.Header{Name: "d", Typeflag: tar.TypeChar}), run.InvalidRequest},
		"no archive":            {[]byte("hello"), run.InvalidRequest},
		"too much":              {packed(t, first, tar.Header{Name: "b", Typeflag: tar.TypeReg, Size: 1 << 20}), run.TooLarge},
	} {
		_, err := g.Put(context.Background(), bytes.NewReader(c.b))
		var e *run.Error
		if !errors.As(err, &e) || e.Code != c.code {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestTheRecordOfAClone(t *testing.T) {
	commit := strings.Repeat("ab", 20)
	in := run.FilesInput{Kind: run.KindGit, URL: "https://git.example.com/a/r.git", Ref: "main", Commit: commit, Depth: 1, Exclude: []string{"*.x"}}
	var named []link.Note
	noList := false
	g := newFilesGuest(t, nil, func(m link.Message, s *link.Stream) {
		c, is := m.(link.Clone)
		if !is || c.Path != DefaultDir || c.URL != in.URL || c.Ref != "main" || c.Commit != commit || c.Depth != 1 || !slices.Equal(c.Exclude, in.Exclude) {
			t.Errorf("%#v", m)
		}
		if len(named) > 0 {
			_ = link.WriteMessage(s, link.Entries{Notes: named})
		}
		n := len(named)
		if noList {
			n = 1 << 20
		}
		tell(s, link.Cloned{Commit: commit, Excluded: n, NoList: noList})
	})
	named = []link.Note{link.NewNote(".env", "an environment file"), link.NewNote("k.pem", "a key")}
	r, err := g.Clone(context.Background(), in)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]any{
		"act": "move", "direction": "in", "via": "clone", "path": DefaultDir, "url": in.URL, "ref": "main", "commit": commit,
		"excluded": []string{".env", "k.pem"}, "excludedCount": int64(2), "fromGuest": []string{"commit", "excluded", "excludedCount"},
	}
	if r.Kind != "file" || fmt.Sprint(r.Attrs) != fmt.Sprint(want) {
		t.Errorf("got  %v\nwant %v", r.Attrs, want)
	}
	// A record has a limit, and names that need more than their length in it count with what they need.
	for what, fill := range map[string]func(){
		"too-large": func() {
			named = nil
			for i := range 40 {
				named = append(named, link.NewNote(fmt.Sprint(i)+strings.Repeat("&", 100), "x"))
			}
		},
		"too-many": func() { named, noList = nil, true },
	} {
		noList = false
		fill()
		r, err := g.Clone(context.Background(), in)
		if err != nil {
			t.Fatal(err)
		}
		if _, there := r.Attrs["excluded"]; there || r.Attrs["listOmitted"] != what || fmt.Sprint(r.Attrs["fromGuest"]) != "[commit excludedCount]" {
			t.Errorf("%s: %v", what, r.Attrs)
		}
		if b, _ := json.Marshal(r.Attrs); len(b) > 32<<10 {
			t.Errorf("%s: the record has %d bytes", what, len(b))
		}
	}
}

func TestWithoutUser(t *testing.T) {
	for in, want := range map[string]string{
		"https://git.example.com/a/r.git":       "https://git.example.com/a/r.git",
		"https://u:p4ss@git.example.com:8443/r": "https://git.example.com:8443/r",
		"https://git.example.com/r?token=p4ss":  "https://git.example.com/r",
		"https://git.example.com/r#p4ss":        "https://git.example.com/r",
		"https://u:p4ss@%zz/":                   "",
	} {
		if got := withoutUser(in); got != want {
			t.Errorf("%s: %q", in, got)
		}
	}
}

func TestACloneThatFails(t *testing.T) {
	in := run.FilesInput{Kind: run.KindGit, URL: "https://git.example.com/r", Commit: strings.Repeat("ab", 20)}
	secret := "the text of the machine"
	g := newFilesGuest(t, nil, func(_ link.Message, s *link.Stream) {
		tell(s, link.Failed{Code: link.FailedOther, Error: secret})
	})
	_, err := g.Clone(context.Background(), in)
	var e *run.Error
	if !errors.As(err, &e) || e.Code != run.InvalidRequest || !strings.Contains(e.Message, "that the server refused") || strings.Contains(e.Message, "private") || strings.Contains(e.Message, secret) {
		t.Errorf("a private one: %v", err)
	}

	// Without its key the clone would only fail, and say something else.
	g = newFilesGuest(t, nil, func(m link.Message, s *link.Stream) {
		t.Errorf("the machine was asked: %#v", m)
		tell(s, link.Failed{Code: link.FailedOther})
	})
	private := in
	private.KubernetesSecret = &run.KubernetesSecretKey{}
	if _, err := g.Clone(context.Background(), private); !errors.As(err, &e) || e.Code != run.NotOffered {
		t.Errorf("a key for the clone: %v", err)
	}

	g = newFilesGuest(t, nil, func(_ link.Message, s *link.Stream) { tell(s, link.Cloned{Commit: strings.Repeat("cd", 20)}) })
	if r, err := g.Clone(context.Background(), in); !errors.Is(err, link.ErrChannel) || r.Kind != "" {
		t.Errorf("another commit: %+v, %v", r, err)
	}

	// A machine that says nothing does not hold the run.
	g = newFilesGuest(t, func(l *run.Limits) { l.Start = 100 * time.Millisecond }, func(link.Message, *link.Stream) {})
	if _, err := g.Clone(context.Background(), in); !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("silence: %v", err)
	}
	if err := g.Base(context.Background()); !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("a silent base: %v", err)
	}
}

type parts map[run.PartName][]byte

func (p parts) put(name run.PartName, r io.Reader) error {
	b, err := io.ReadAll(r)
	if err == nil {
		p[name] = b
	}
	return err
}

func yes() *bool { b := true; return &b }

func TestTheResult(t *testing.T) {
	g := newFilesGuest(t, nil, func(m link.Message, s *link.Stream) {
		switch m := m.(type) {
		case link.Result:
			if m.Form == link.PatchForm {
				tellFiles(s, []link.Entry{aFile(link.PatchName, "a patch")}, "a patch")
				return
			}
			tellFiles(s, []link.Entry{
				aFile("a/b", "one"), {Path: "gone", Kind: link.DeletedEntry}, {Path: "l", Kind: link.LinkEntry, Target: "a"},
				{Path: "also", Kind: link.DeletedEntry}, aFile("c", "two"),
			}, "onetwo")
		case link.Get:
			switch m.Path {
			case "/out/one", "/w/app/app":
				tellFiles(s, []link.Entry{aFile(m.Path[strings.LastIndex(m.Path, "/")+1:], "1")}, "1")
			case "/w/app": // a folder with a file of its own name
				tellFiles(s, []link.Entry{aFile("app", "2")}, "2")
			case "/w/d":
				tellFiles(s, []link.Entry{aFile("x", "3"), aFile("y/z", "4")}, "34")
			default:
				tell(s, link.Failed{Code: link.FailedNotFound, Error: "no such thing"})
			}
		}
	})
	got := parts{}
	_, err := g.Collect(context.Background(), run.ResultRequest{Changes: yes(), Outputs: []string{"/w/d/y", "/w/d", "/out/one", "/w/app", "/none", "/w/d/"}}, got.put)
	if err == nil || !strings.Contains(err.Error(), "not_found") {
		t.Errorf("what is missing was not said: %v", err)
	}
	seen := map[string]bool{}
	for range len(g.ids) { // each was answered, so each is here
		id := <-g.ids
		if seen[id] {
			t.Errorf("the stream %s came twice", id)
		}
		seen[id] = true
	}
	if len(seen) != 10 {
		t.Errorf("%d requests: %v", len(seen), seen)
	}
	if string(got[run.PartPatch]) != "a patch" {
		t.Errorf("the patch: %q", got[run.PartPatch])
	}
	if l := read(t, got[run.PartChanges]); l != `deleted.json=["also","gone"] files/a/b=one files/l=a files/c=two` {
		t.Errorf("the changes: %s", l)
	}
	if l := read(t, got[run.PartOutputs]); l != "out/one=1 w/app/app=2 w/d/x=3 w/d/y/z=4" {
		t.Errorf("the outputs: %s", l)
	}
}

func TestTheResultSaysWhatItLeftOut(t *testing.T) {
	g := newFilesGuest(t, nil, func(m link.Message, s *link.Stream) {
		note := link.Note{Path: "locked", Reason: "it cannot be read"}
		var list []link.Entry
		contents := ""
		if r, is := m.(link.Result); is && r.Form == link.PatchForm {
			list, contents = []link.Entry{aFile(link.PatchName, "p")}, "p"
		} else {
			list, contents = []link.Entry{aFile("a", "1")}, "1"
		}
		sum := sha512.Sum384([]byte(contents))
		tell(s, link.Entries{Notes: []link.Note{note}}, link.Entries{Entries: list},
			link.Data{Bytes: []byte(contents)}, link.End{Digest: hex.EncodeToString(sum[:])})
	})
	r, err := g.Collect(context.Background(), run.ResultRequest{Changes: yes(), Outputs: []string{"/w/d"}}, parts{}.put)
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"locked", "w/d/locked"}
	if r.Kind != "system" || r.Attrs["unreadCount"] != 2 || !reflect.DeepEqual(r.Attrs["unread"], want) {
		t.Errorf("%+v", r)
	}
	many := map[string]bool{}
	for i := range 100 {
		many[fmt.Sprintf("f%03d", i)] = true
	}
	if r := leftOut(many); r.Attrs["unreadCount"] != 100 || len(r.Attrs["unread"].([]string)) != mostUnread {
		t.Errorf("%+v", r)
	}
}

// Nothing of a part is given on before all of it was checked, and a part that fails takes no other with it.
func TestAPartThatFails(t *testing.T) {
	g := newFilesGuest(t, nil, func(m link.Message, s *link.Stream) {
		if r, is := m.(link.Result); is && r.Form == link.PatchForm {
			tell(s, link.Failed{Code: link.FailedTooLarge, Error: "large"})
			return
		}
		tellFiles(s, []link.Entry{aFile("a", "one")}, "one")
	})
	got := parts{}
	_, err := g.Collect(context.Background(), run.ResultRequest{Changes: yes()}, got.put)
	if err == nil || !strings.Contains(err.Error(), "the part patch") || got[run.PartPatch] != nil || got[run.PartChanges] == nil {
		t.Errorf("%v, %v", err, got)
	}

	g = newFilesGuest(t, nil, func(_ link.Message, s *link.Stream) {
		tell(s, link.Entries{Entries: []link.Entry{aFile("a", "one")}}, link.Data{Bytes: []byte("one")}, link.End{Digest: strings.Repeat("0", 96)})
	})
	got = parts{}
	if _, err := g.Collect(context.Background(), run.ResultRequest{Outputs: []string{"/a"}}, got.put); err == nil || len(got) != 0 {
		t.Errorf("a wrong digest: %v, %v", err, got)
	}

	g = newFilesGuest(t, func(l *run.Limits) { l.ResultBytes = 2 }, func(_ link.Message, s *link.Stream) {
		tellFiles(s, []link.Entry{aFile("a", "one")}, "one")
	})
	if _, err := g.Collect(context.Background(), run.ResultRequest{Outputs: []string{"/a"}}, got.put); err == nil || len(got) != 0 {
		t.Errorf("more than the limit: %v, %v", err, got)
	}
}

// A caller that stops reading does not hold the keeper.
func TestAPutThatStops(t *testing.T) {
	large := strings.Repeat("x", 60_000)
	g := newFilesGuest(t, nil, func(_ link.Message, s *link.Stream) { tellFiles(s, []link.Entry{aFile(link.PatchName, large)}, large) })
	stop := errors.New("the store is full")
	over := make(chan error, 1)
	go func() {
		_, err := g.Collect(context.Background(), run.ResultRequest{Changes: yes()}, func(_ run.PartName, r io.Reader) error {
			_, _ = r.Read(make([]byte, 1))
			return stop
		})
		over <- err
	}()
	select {
	case err := <-over:
		if !errors.Is(err, stop) {
			t.Error(err)
		}
	case <-time.After(30 * time.Second):
		t.Fatal("it hangs")
	}
}
