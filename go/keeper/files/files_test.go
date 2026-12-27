package files

import (
	"bytes"
	"context"
	"crypto/sha512"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
)

const patience = 20 * time.Second

func within(t *testing.T) context.Context {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), patience)
	t.Cleanup(cancel)
	return ctx
}

// guest starts a link whose guest answers each request with answer, and gives the keeper's end.
func guest(t *testing.T, answer func(m link.Message, s *link.Stream)) *link.Link {
	t.Helper()
	gc, gp, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	kc, kp, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	keeper, err := link.Keeper(link.Config{Identity: kc, Peer: gp})
	if err != nil {
		t.Fatal(err)
	}
	g, err := link.Guest(link.Config{Identity: gc, Peer: kp}, func(context.Context) (net.Conn, error) {
		a, b := net.Pipe()
		go func() { _ = keeper.Attach(b) }()
		return a, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	over := make(chan struct{})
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
			answer(m, s)
		}
	}()
	t.Cleanup(func() { _, _ = keeper.Close(), g.Close(); <-over })
	return keeper
}

// say answers with ms and ends the stream.
func say(ms ...link.Message) func(link.Message, *link.Stream) { return sayRaw("", ms...) }

// sayRaw sends list first, a message of entries that package link itself would not send.
func sayRaw(list string, ms ...link.Message) func(link.Message, *link.Stream) {
	return func(_ link.Message, s *link.Stream) {
		if list != "" {
			b := binary.BigEndian.AppendUint32(nil, uint32(1+len(list))) //nolint:gosec // short
			_, _ = s.Write(append(append(b, 0x81), list...))
		}
		for _, m := range ms {
			_ = link.WriteMessage(s, m) // fails when the keeper gave up
		}
		_ = s.CloseWrite()
	}
}

func digest(content string) link.End {
	sum := sha512.Sum384([]byte(content))
	return link.End{Digest: hex.EncodeToString(sum[:])}
}

// files is the answer that gives one file.
func files(path, content string) []link.Message {
	return []link.Message{
		link.Entries{Entries: []link.Entry{{Path: path, Kind: link.FileEntry, Size: int64(len(content))}}},
		link.Data{Bytes: []byte(content)}, digest(content),
	}
}

type taken map[string]string

func (k taken) take() Take {
	return Take{
		Begin: func(t *link.Tree) error {
			for _, e := range t.Entries {
				k[e.Path] = e.Kind
			}
			return nil
		},
		File: func(e link.Entry, r io.Reader) error {
			b, err := io.ReadAll(r)
			k[e.Path] = string(b)
			return err
		},
	}
}

func tree(t *testing.T, size int64) *link.Tree {
	t.Helper()
	tr := link.NewTree(0)
	if err := tr.Add(link.Entry{Path: "a", Kind: link.FileEntry, Size: size}); err != nil {
		t.Fatal(err)
	}
	return tr
}

func TestRequests(t *testing.T) {
	commit := strings.Repeat("ab", 20)
	got := taken{}
	l := guest(t, func(m link.Message, s *link.Stream) {
		switch m := m.(type) {
		case link.Put:
			err := link.ReadFiles(s, link.KeeperSide, 0, got.take().Begin, got.take().File)
			if err != nil {
				t.Errorf("put %s: %v", m.Path, err)
			}
			say(link.Done{})(m, s)
		case link.Get:
			say(files("b", m.Path)...)(m, s)
		case link.Clone:
			say(link.Entries{Notes: []link.Note{link.NewNote(".env", "x")}}, link.Cloned{Commit: commit, Excluded: 1})(m, s)
		case link.Base:
			say(link.Done{})(m, s)
		case link.Result:
			if m.Form == link.PatchForm {
				say(files(link.PatchName, "the patch")...)(m, s)
				return
			}
			say(link.Entries{Entries: []link.Entry{{Path: "gone", Kind: link.DeletedEntry}}}, digest(""))(m, s)
		}
	})
	ctx := within(t)
	content := strings.Repeat("x", 1<<20) // more than a stream holds
	if err := Put(ctx, l, "1", "/w", tree(t, 1<<20), func(link.Entry) (io.ReadCloser, error) {
		return io.NopCloser(strings.NewReader(content)), nil
	}); err != nil || got["a"] != content {
		t.Errorf("put: %v, %d bytes", err, len(got["a"]))
	}
	if err := Base(ctx, l, "2", "/w"); err != nil {
		t.Errorf("base: %v", err)
	}
	here := taken{}
	if err := Get(ctx, l, "3", link.Get{Path: "/w/b"}, here.take()); err != nil || here["b"] != "/w/b" {
		t.Errorf("get: %v, %v", err, here)
	}
	cloned, notes, err := Clone(ctx, l, "4", link.Clone{Path: "/w", URL: "https://git.example/a", Commit: commit})
	if err != nil || cloned.Commit != commit || len(notes) != 1 {
		t.Errorf("clone: %+v, %v, %v", cloned, notes, err)
	}
	here = taken{}
	if err := Changes(ctx, l, "5", 0, here.take()); err != nil || here["gone"] != link.DeletedEntry {
		t.Errorf("changes: %v, %v", err, here)
	}
	var patch bytes.Buffer
	if err := Patch(ctx, l, "6", 0, &patch); err != nil || patch.String() != "the patch" {
		t.Errorf("patch: %v, %q", err, &patch)
	}
}

// A guest that breaks a rule loses the link, and the caller gets an error in every case.
func TestAHostileGuest(t *testing.T) {
	commit, other := strings.Repeat("ab", 20), strings.Repeat("cd", 20)
	get := func(l *link.Link) error {
		return Get(within(t), l, "f", link.Get{Path: "/w", MaxBytes: 100}, taken{}.take())
	}
	without := func(l *link.Link) error {
		return Get(within(t), l, "f", link.Get{Path: "/w", WithoutGit: true}, taken{}.take())
	}
	changes := func(l *link.Link) error { return Changes(within(t), l, "f", 0, taken{}.take()) }
	patch := func(l *link.Link) error { return Patch(within(t), l, "f", 0, io.Discard) }
	base := func(l *link.Link) error { return Base(within(t), l, "f", "/w") }
	clone := func(l *link.Link) error {
		_, _, err := Clone(within(t), l, "f", link.Clone{Path: "/w", URL: "https://git.example/a", Commit: commit})
		return err
	}
	gone := link.Entries{Entries: []link.Entry{{Path: "a", Kind: link.DeletedEntry}}}
	note := link.Entries{Notes: []link.Note{link.NewNote("a", "x")}}
	var many []link.Message
	for range mostNamed/1000 + 1 {
		var part link.Entries
		for i := range 1000 {
			part.Notes = append(part.Notes, link.NewNote(fmt.Sprint(i), "x"))
		}
		many = append(many, part)
	}
	for name, c := range map[string]struct {
		ask    func(*link.Link) error
		answer []link.Message
	}{
		"files without an end":       {get, files("a", "x")[:2]},
		"a wrong digest":             {get, append(files("a", "x")[:2:2], digest("y"))},
		"a deleted path in a get":    {get, []link.Message{gone, digest("")}},
		"more after the answer":      {get, append(files("a", "x"), link.Done{})},
		"done for a get":             {get, []link.Message{link.Done{}}},
		".git where it was left out": {without, files("a/.GIT/config", "x")},
		".git in the changes":        {changes, files(".git/hooks/post-checkout", "x")},
		"a link into .git":           {without, []link.Message{link.Entries{Entries: []link.Entry{{Path: "a", Kind: link.LinkEntry, Target: "x/.Git/config"}}}, digest("")}},
		"a name for a Mac's .git":    {changes, files(".g\u200cit/config", "x")},
		"two cases of one path":      {changes, []link.Message{link.Entries{Entries: []link.Entry{{Path: "a", Kind: link.FolderEntry}, {Path: "A", Kind: link.LinkEntry, Target: "b"}}}, digest("")}},
		"a patch of another name":    {patch, files("a", "x")},
		"a patch of nothing":         {patch, []link.Message{digest("")}},
		"files for a base":           {base, files("a", "x")},
		"another commit":             {clone, []link.Message{link.Cloned{Commit: other}}},
		"files in a clone":           {clone, append(files("a", "x")[:1:1], link.Cloned{Commit: commit})},
		"names that do not add up":   {clone, []link.Message{note, link.Cloned{Commit: commit, Excluded: 2}}},
		"names and no list":          {clone, []link.Message{note, link.Cloned{Commit: commit, Excluded: 1, NoList: true}}},
		"too many names":             {clone, append(many, link.Cloned{Commit: commit, Excluded: 1000 * len(many)})},
	} {
		t.Run(name, func(t *testing.T) {
			l := guest(t, say(c.answer...))
			if err := c.ask(l); !errors.Is(err, link.ErrChannel) {
				t.Errorf("%v", err)
			}
			if _, err := l.OpenChannel(within(t), link.FilesChannel, "next"); err == nil {
				t.Error("the link stands")
			}
		})
	}

	for name, c := range map[string]struct {
		list string
		ok   bool
	}{
		"a folder":              {`{"entries":[{"path":"a","kind":"folder"}]}`, true}, // so the form is right
		"a path that climbs":    {`{"entries":[{"path":"../a","kind":"folder"}]}`, false},
		"a link that leads out": {`{"entries":[{"path":"a","kind":"link","target":"/etc"}]}`, false},
	} {
		t.Run(name, func(t *testing.T) {
			err := get(guest(t, sayRaw(c.list, digest(""))))
			if c.ok && err != nil || !c.ok && !errors.Is(err, link.ErrChannel) {
				t.Errorf("%v", err)
			}
		})
	}

	// These say nothing about the guest: the link stands.
	for name, c := range map[string]struct {
		ask    func(*link.Link) error
		answer []link.Message
		want   error
	}{
		"above the limit": {get, files("a", strings.Repeat("x", 101)), link.ErrTooLarge},
		"no answer":       {base, nil, io.ErrUnexpectedEOF},
		"half a clone":    {clone, []link.Message{note}, io.ErrUnexpectedEOF},
	} {
		t.Run(name, func(t *testing.T) {
			l := guest(t, say(c.answer...))
			if err := c.ask(l); !errors.Is(err, c.want) {
				t.Errorf("%v", err)
			}
			if _, err := l.OpenChannel(within(t), link.FilesChannel, "next"); err != nil {
				t.Errorf("the link ended: %v", err)
			}
		})
	}
}

func TestARefusal(t *testing.T) {
	no := link.Failed{Code: link.FailedRefused, Error: "\x1b[31mtrust me"}
	l := guest(t, say(no))
	ctx := within(t)
	endless := func(link.Entry) (io.ReadCloser, error) { return io.NopCloser(zeros{}), nil }
	_, _, cloneErr := Clone(ctx, l, "4", link.Clone{Path: "/w", URL: "https://git.example/a"})
	for name, err := range map[string]error{
		"put":   Put(ctx, l, "1", "/w", tree(t, 1<<32), endless), // refused long before its end
		"get":   Get(ctx, l, "2", link.Get{Path: "/w"}, taken{}.take()),
		"base":  Base(ctx, l, "3", "/w"),
		"clone": cloneErr,
		"patch": Patch(ctx, l, "5", 0, io.Discard),
	} {
		var said *link.FailedError
		if !errors.As(err, &said) || said.Code != link.FailedRefused || strings.Contains(err.Error(), "trust") {
			t.Errorf("%s: %v", name, err)
		}
	}
}

type zeros struct{}

func (zeros) Read(p []byte) (int, error) { clear(p); return len(p), nil }

// A file that cannot be read here must not count as sent, and a guest that says nothing holds nobody.
func TestATransferThatStops(t *testing.T) {
	asked, ended := make(chan struct{}, 2), make(chan error, 2)
	l := guest(t, func(_ link.Message, s *link.Stream) {
		asked <- struct{}{}
		go func() {
			_, err := io.Copy(io.Discard, s)
			ended <- err
		}()
	})
	mine := errors.New("mine")
	if err := Put(within(t), l, "1", "/w", tree(t, 5), func(link.Entry) (io.ReadCloser, error) {
		<-asked
		return nil, mine
	}); !errors.Is(err, mine) {
		t.Errorf("%v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	go func() { <-asked; cancel() }()
	if err := Get(ctx, l, "2", link.Get{Path: "/w"}, taken{}.take()); !errors.Is(err, context.Canceled) {
		t.Errorf("%v", err)
	}
	for range 2 {
		select {
		case err := <-ended:
			if err == nil {
				t.Error("the guest was not told")
			}
		case <-time.After(patience):
			t.Fatal("the guest waits")
		}
	}
}
