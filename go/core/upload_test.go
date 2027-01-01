package core

import (
	"context"
	"crypto/sha512"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"strings"
	"testing"
	"testing/iotest"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

var bob = record.Actor{Kind: "person", ID: "bob", VouchedBy: "cluster"}

func declared(content string) intake.File {
	sum := sha512.Sum384([]byte(content))
	return intake.File{Kind: intake.FileUpload, Name: "files", Size: int64(len(content)), SHA384: hex.EncodeToString(sum[:]), By: bob}
}

func fine() error { return nil }

func TestAnUploadInParts(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	content := strings.Repeat("a secret archive ", 20000)
	want, half := declared(content), len(content)/2
	take := func(at int, part io.Reader, received int, why error) {
		t.Helper()
		if n, err := c.Upload(t.Context(), runA, want, int64(at), part, fine); !errors.Is(err, why) || why == nil && err != nil || n != int64(received) {
			t.Fatal(n, err)
		}
		if n, err := c.Uploaded(t.Context(), runA, want); err != nil || n != int64(received) {
			t.Fatal(n, err)
		}
	}
	take(5, strings.NewReader("x"), 0, ErrPosition)
	take(0, strings.NewReader(content[:half]), half, nil)
	take(0, strings.NewReader(content[:half]), half, ErrPosition)
	// The connection breaks in the middle, and what came counts.
	broken := errors.New("broken")
	take(half, io.MultiReader(strings.NewReader(content[half:half+100]), iotest.ErrReader(broken)), half+100, broken)
	if files := must(c.List(t.Context(), runA)); len(files) != 0 {
		t.Fatal("a part is there as a file", files)
	}
	take(half+100, strings.NewReader(content[half+100:]), len(content), nil)
	take(0, strings.NewReader(content), len(content), ErrPosition)
	take(len(content), strings.NewReader("x"), len(content), ErrPosition)
	for _, path := range objectFiles(t, p.options.Dir) {
		if strings.Contains(string(must(os.ReadFile(path))), "secret") {
			t.Error("the disk has it in the clear")
		}
	}
	file, text, err := c.Open(t.Context(), runA, intake.FileUpload, "files")
	must(0, err)
	if got := must(io.ReadAll(text)); string(got) != content || file != want {
		t.Error(len(got), file)
	}
	must(0, text.Close())

	// The keeper confirms it, once the log has begun.
	k := p.keeper(c, runA, 1, spool1)
	k.hello()
	for range 2 {
		if err := c.DropUpload(t.Context(), k.who, want); !intake.IsCode(err, intake.CodeRefused) {
			t.Error("it went while the run waits", err)
		}
		k.send(event("a packet was stopped")) // a record before the start changes nothing
	}
	k.send(start())
	other := want
	other.SHA384 = strings.Repeat("0", 96)
	must(0, c.DropUpload(t.Context(), k.who, other))
	if len(must(c.List(t.Context(), runA))) != 1 {
		t.Error("another one went")
	}
	if err := c.DropUpload(t.Context(), intake.Keeper{Run: runA, Number: 2}, want); err == nil {
		t.Error("a keeper that said no hello takes it away")
	}
	for range 2 {
		must(0, c.DropUpload(t.Context(), k.who, want))
	}
	if files := must(c.List(t.Context(), runA)); len(files) != 0 {
		t.Error(files)
	}
}

// What is not the declared content leaves nothing, takes no room, and the upload begins again.
func TestAnUploadThatIsNotTheDeclaredOne(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	content := strings.Repeat("x", 100000)
	want := declared(content)
	over := errors.New("the access is over")
	for name, one := range map[string]struct {
		part string
		last func() error
		why  error
	}{
		"another content": {content[1:] + "y", fine, ErrDigest},
		"a byte more":     {content + "x", fine, ErrTooLong},
		"no access now":   {content, func() error { return over }, over},
	} {
		must(c.Upload(t.Context(), runA, want, 0, strings.NewReader(one.part[:50]), fine))
		if n, err := c.Upload(t.Context(), runA, want, 50, strings.NewReader(one.part[50:]), one.last); !errors.Is(err, one.why) || n != 0 {
			t.Errorf("%s: %d %v", name, n, err)
		}
		if n, err := c.Uploaded(t.Context(), runA, want); n != 0 || err != nil {
			t.Errorf("%s: %d %v", name, n, err)
		}
		if row, _, err := c.state.run(runA); err != nil || len(must(c.List(t.Context(), runA))) != 0 || len(objectFiles(t, p.options.Dir)) != 0 {
			t.Errorf("%s left something: %+v %v", name, row, err)
		}
	}
	if n := must(c.Upload(t.Context(), runA, want, 0, strings.NewReader(content), fine)); n != want.Size {
		t.Error(n)
	}
}

// A run has one upload: while one is open no other file is taken, and after it none either.
func TestASecondUploadForTheSameRun(t *testing.T) {
	c := newPlace(t).open()
	want, other := declared("0123456789"), declared("9876543210")
	must(c.Upload(t.Context(), runA, want, 0, strings.NewReader("01"), fine))
	if _, err := c.Upload(t.Context(), runA, other, 0, strings.NewReader("98"), fine); err == nil {
		t.Error("another file beside the open one")
	}
	must(c.Upload(t.Context(), runA, want, 2, strings.NewReader("23456789"), fine))
	for _, file := range []intake.File{want, other} {
		n, err := c.Upload(t.Context(), runA, file, 0, strings.NewReader("0123456789"), fine)
		if file.SHA384 == want.SHA384 && (!errors.Is(err, ErrPosition) || n != want.Size) {
			t.Errorf("the same again: %d %v", n, err)
		}
		if file.SHA384 != want.SHA384 && n == file.Size && err == nil {
			t.Error("another file after the first")
		}
	}
	if files := must(c.List(t.Context(), runA)); len(files) != 1 || files[0].SHA384 != want.SHA384 {
		t.Errorf("the run has %+v", files)
	}
}

func TestAnUploadCountsAgainstTheQuota(t *testing.T) {
	p := newPlace(t)
	p.options.Quota = 200000
	c := p.open()
	content := strings.Repeat("x", 300000)
	if _, err := c.Upload(t.Context(), runA, declared(content), 0, strings.NewReader(content), fine); !errors.Is(err, ErrNoRoom) {
		t.Fatal(err)
	}
	if known, _, err := c.Look(t.Context(), runA); err != nil || known.Cut {
		t.Error("an upload cut the run off", err)
	}
	small := strings.Repeat("x", 150000)
	for range 3 { // a room that was not given back would be used up
		if _, err := c.Upload(t.Context(), runA, declared(small), 0, strings.NewReader(small), func() error { return io.ErrNoProgress }); !errors.Is(err, io.ErrNoProgress) {
			t.Fatal(err)
		}
	}
	must(c.Upload(t.Context(), runA, declared(small), 0, strings.NewReader(small), fine))
}

func TestUploadsThatNobodyFinishes(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	want := declared("0123456789")
	name := func(i int) string {
		return runA[:len(runA)-2] + string("0123456789"[i/10]) + string("0123456789"[i%10])
	}
	for i := range personUploads {
		must(c.Upload(t.Context(), name(i), want, 0, strings.NewReader("01"), fine))
	}
	if _, err := c.Upload(t.Context(), name(50), want, 0, strings.NewReader("01"), fine); !intake.IsCode(err, intake.CodeBusy) {
		t.Error("one person has more than his part", err)
	}
	other := want
	other.By.ID = "carol"
	idle := c.uploads.idle
	c.uploads.idle = time.Millisecond
	must(c.Upload(t.Context(), name(50), other, 0, strings.NewReader("01"), fine))
	for until := time.Now().Add(30 * time.Second); must(c.Uploaded(t.Context(), name(50), other)) != 0; time.Sleep(time.Millisecond) {
		if time.Now().After(until) {
			t.Fatal("an upload that goes on no more is kept")
		}
	}
	if _, err := c.Upload(t.Context(), name(50), other, 2, strings.NewReader("23456789"), fine); !errors.Is(err, ErrPosition) {
		t.Error(err)
	}
	c.uploads.idle = idle
	// The core ends while 16 are open, one of them in the middle of a part.
	in, feed := io.Pipe()
	done := make(chan error, 1)
	ending := c // c is opened again below, while these may still run
	go func() {
		_, err := ending.Upload(context.Background(), name(0), want, 2, in, fine)
		done <- err
	}()
	must(feed.Write([]byte("2")))
	go func() {
		<-ending.stopped
		_, _ = feed.Write([]byte("3"))
		_, _ = feed.Write([]byte("4"))
		_ = feed.Close()
	}()
	must(0, c.Close())
	if err := <-done; !errors.Is(err, ErrClosed) {
		t.Error("a part was taken by a core that has ended:", err)
	}
	if _, err := ending.Upload(t.Context(), name(0), want, 0, strings.NewReader("23"), fine); !errors.Is(err, ErrClosed) {
		t.Error("a part after the end:", err)
	}
	c = p.open()
	if n := must(c.Uploaded(t.Context(), name(0), want)); n != 0 || len(objectFiles(t, p.options.Dir)) != 0 {
		t.Error("something is left", n)
	}
}

// The check stands in the part itself: nothing else has to notice the end of the core first.
func TestAPartAfterTheCoreBeganToEnd(t *testing.T) {
	from, to := io.Pipe()
	u := &upload{want: intake.File{Size: 4}, to: to, done: make(chan struct{})}
	var kept []byte
	go func() {
		kept, u.err = io.ReadAll(from)
		close(u.done)
	}()
	stopped := make(chan struct{})
	close(stopped)
	received, err := u.take(strings.NewReader("ab"), func() error { return nil }, stopped)
	if !errors.Is(err, ErrClosed) || received != 0 || len(kept) != 0 {
		t.Error(received, len(kept), err)
	}
}
