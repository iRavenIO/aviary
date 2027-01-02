package keeper

import (
	"bytes"
	"context"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
)

// standCore stands in for the core and keeps what it takes in memory.
type standCore struct {
	mu     sync.Mutex
	hellos int
	spool  string
	items  []intake.Item
	files  map[string][]byte // kind/name
	puts   int
	order  []string // the names of the files as they came
	state  string
	cut    string
	fault  error         // the answer to everything
	hang   chan struct{} // nothing is answered until it is closed
	batch  func(intake.Batch) error
	pause  time.Duration // before each piece of a file
	// upload gives what the n-th request for the upload of the run gets, from 1. nil: there is none.
	upload           func(n int) (io.ReadCloser, error)
	uploads, dropped int
	before           []byte // the state of the run that this one goes on from
}

func (c *standCore) OpenUpload(ctx context.Context, _ string, _ int64, _ string) (io.ReadCloser, error) {
	c.mu.Lock()
	c.uploads++
	n, give := c.uploads, c.upload
	c.mu.Unlock()
	if give == nil {
		return nil, errors.New("there is no upload")
	}
	return give(n)
}

// OpenFile gives the state of the run before, which the core reads only for its creator.
func (c *standCore) OpenFile(context.Context, string, string) (io.ReadCloser, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.before == nil {
		return nil, &intake.Fault{Code: intake.CodeNotFound, Message: "there is no saved state"}
	}
	return io.NopCloser(bytes.NewReader(c.before)), nil
}

// SignKeys signs nothing: it gives the keys back in the form of a signed object.
func (c *standCore) SignKeys(_ context.Context, r intake.KeyRequest) ([]byte, error) {
	if len(r.Keys) != 1 || r.Seconds < 1 {
		return nil, errors.New("no key")
	}
	return fmt.Appendf(nil, `{"keys":[%q],"signatures":[{"alg":"ml-dsa-87","key_id":"sha384:aa","sig":"AA=="}]}`, base64.StdEncoding.EncodeToString(r.Keys[0].Public)), nil
}

func (c *standCore) DropUpload(context.Context, string, int64, string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	// The core takes it only after the start marker.
	if !slices.ContainsFunc(c.items, func(i intake.Item) bool { return i.Kind == intake.ItemStart }) {
		return errors.New("an upload goes after the start marker")
	}
	c.dropped++
	return nil
}

func (c *standCore) enter(ctx context.Context) error {
	c.mu.Lock()
	fault, hang := c.fault, c.hang
	c.mu.Unlock()
	if hang != nil {
		select {
		case <-hang:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return fault
}

func (c *standCore) set(f func()) { c.mu.Lock(); defer c.mu.Unlock(); f() }

func (c *standCore) Hello(ctx context.Context, h intake.Hello) (intake.Welcome, error) {
	if err := c.enter(ctx); err != nil {
		return intake.Welcome{}, err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.hellos++
	c.spool = h.Spool
	state := c.state
	if state == "" {
		state = intake.RunNew
	}
	return intake.Welcome{State: state, Position: int64(len(c.items)), Cut: c.cut}, nil
}

func (c *standCore) Send(ctx context.Context, b intake.Batch) (intake.Taken, error) {
	if err := c.enter(ctx); err != nil {
		return intake.Taken{}, err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.batch != nil {
		if err := c.batch(b); err != nil {
			return intake.Taken{}, err
		}
	}
	at := int64(len(c.items))
	if b.First > at+1 || b.Spool != c.spool {
		return intake.Taken{}, &intake.Fault{Code: intake.CodeGap, Position: at}
	}
	c.items = append(c.items, b.Items[min(at+1-b.First, int64(len(b.Items))):]...)
	return intake.Taken{Position: int64(len(c.items)), Cut: c.cut}, nil
}

func (c *standCore) PutFile(ctx context.Context, kind, name string, content io.Reader) (intake.File, error) {
	if err := c.enter(ctx); err != nil {
		return intake.File{}, err
	}
	c.mu.Lock()
	pause := c.pause
	c.mu.Unlock()
	var b []byte
	var err error
	if pause > 0 {
		b, err = pieces(content, pause)
	} else {
		b, err = io.ReadAll(content)
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if err != nil {
		return intake.File{}, err
	}
	if c.state != intake.RunLive && !slices.ContainsFunc(c.items, func(i intake.Item) bool { return i.Kind == intake.ItemStart }) {
		return intake.File{}, &intake.Fault{Code: intake.CodeRefused, Message: "there is no start"}
	}
	if slices.ContainsFunc(c.items, func(i intake.Item) bool { return i.Kind == intake.ItemEnd }) {
		return intake.File{}, &intake.Fault{Code: intake.CodeRefused, Message: "the run is over"}
	}
	if c.files == nil {
		c.files = map[string][]byte{}
	}
	c.files[kind+"/"+name] = b
	c.order = append(c.order, name)
	c.puts++
	return fileOf(kind+"/"+name, b), nil
}

func fileOf(key string, b []byte) intake.File {
	sum := sha512.Sum384(b)
	kind, name, _ := strings.Cut(key, "/")
	return intake.File{Kind: kind, Name: name, Size: int64(len(b)), SHA384: hex.EncodeToString(sum[:])}
}

func (c *standCore) Files(ctx context.Context) ([]intake.File, error) {
	if err := c.enter(ctx); err != nil {
		return nil, err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	var all []intake.File
	for key, b := range c.files {
		all = append(all, fileOf(key, b))
	}
	return all, nil
}

// logged is one record as the tests read it.
type logged struct {
	Type, Kind, Origin, Trust, Outcome, Summary string
	Actor                                       string
	Attrs                                       map[string]any
}

// word names a record: a marker, a step, a wall, or the helper that reported it.
func (l logged) word() string {
	for _, k := range []string{"marker", "step", "wall", "alert"} {
		if v, ok := l.Attrs[k].(string); ok {
			return v
		}
	}
	if n, ok := l.Attrs["connectionId"].(float64); ok {
		for name, code := range helperCodes {
			if uint64(n)&3 == code {
				return name
			}
		}
	}
	return l.Kind
}

func (c *standCore) records() []logged {
	c.mu.Lock()
	defer c.mu.Unlock()
	var all []logged
	for _, i := range c.items {
		l := logged{Type: i.Kind, Attrs: map[string]any{}}
		a := i.Event.Actor
		switch i.Kind {
		case intake.ItemEvent:
			e := i.Event
			l.Kind, l.Origin, l.Trust, l.Outcome, l.Summary = e.Kind, e.Origin, e.Trust, e.Outcome, e.Summary
			if b, err := e.Attrs.Canonical(); err == nil {
				_ = json.Unmarshal(b, &l.Attrs)
			}
		case intake.ItemStart:
			l.Attrs["marker"], a = "start", &i.Actor
		case intake.ItemEnd:
			l.Attrs["marker"], l.Attrs["state"], a = "end", i.End.State, i.End.Actor
			if i.End.Failure != "" {
				l.Attrs["failure"], l.Attrs["failureText"] = i.End.Failure, i.End.FailureText
			}
		case intake.ItemLoss:
			l.Kind, l.Attrs["count"] = "loss", i.Loss.Count
		}
		if a != nil {
			l.Actor = a.Kind + ":" + a.ID
		}
		all = append(all, l)
	}
	return all
}

// text gives the whole log, one line of JSON for each record.
func (c *standCore) text() string {
	var s strings.Builder
	for _, l := range c.records() {
		b, _ := json.Marshal(l)
		s.Write(append(b, '\n'))
	}
	return s.String()
}

func (c *standCore) words() string {
	var all []string
	for _, l := range c.records() {
		all = append(all, l.word())
	}
	return strings.Join(all, " ")
}
