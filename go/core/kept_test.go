package core

import (
	"io"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
)

func isMarkedFull(c *Core) bool {
	c.space.mu.Lock()
	defer c.space.mu.Unlock()
	return c.space.full
}

// An export that has no room ends alone. It cuts off no run.
func TestAnExportWithoutRoomEndsAlone(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	for range 4 {
		items := make([]intake.Item, 100)
		for i := range items {
			items[i] = event(strings.Repeat("x", 199))
		}
		k.send(items...)
	}
	k.send(end("completed"))
	other := p.keeper(c, runB, 1, spool2)
	other.send(start())
	reserve := c.Reserve
	calls := 0
	for name, free := range map[string]func() (int64, error){
		"from the start":        func() (int64, error) { return 2*reserve - 1, nil },
		"less than the reserve": func() (int64, error) { return reserve - 1, nil },
		"in the middle": func() (int64, error) {
			calls++
			return map[bool]int64{true: 1 << 40, false: reserve / 2}[calls <= 3], nil
		},
	} {
		before := c.free
		c.free = free
		out, err := c.Export(t.Context(), runA, false)
		c.free = before
		if err == nil {
			_ = out.Close()
			t.Errorf("%s: the export took the room of the runs", name)
		}
		if isMarkedFull(c) {
			t.Fatalf("%s: an export cut every run off", name)
		}
	}
	if calls < 4 {
		t.Error("nobody looked in the middle", calls)
	}
	if taken := other.send(event("goes on")); taken.Cut != "" {
		t.Error(taken)
	}
	exported(t, c, runA, false)
}

// The end of the core comes while a file is written into the log. Both come to their end.
func TestTheEndWhileAFileIsKept(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	closed := make(chan error, 1)
	calls, free := 0, c.free
	c.free = func() (int64, error) {
		// The second look at the disk is after the last byte, for the rest of the block.
		if calls++; calls == 2 {
			go func() { closed <- c.Close() }()
			for c.using.TryRLock() {
				c.using.RUnlock()
				time.Sleep(time.Millisecond)
			}
		}
		return free()
	}
	done := make(chan error, 1)
	go func() {
		_, err := c.PutFile(t.Context(), k.who, intake.FileResult, "r", strings.NewReader("x"))
		done <- err
	}()
	for _, wait := range []chan error{done, closed} {
		select {
		case <-wait:
		case <-time.After(20 * time.Second):
			t.Fatal("the core cannot end")
		}
	}
}

// The log says of no file that it was kept when it has no place.
func TestAFileWithoutAPlaceIsNotInTheLog(t *testing.T) {
	p := newPlace(t)
	p.options.Quota = 200_000
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	c.nameLimit = listed("short")
	for name, content := range map[string]io.Reader{strings.Repeat("n", 300): strings.NewReader("x"), "short": strings.NewReader(strings.Repeat("x", 300_000))} {
		if _, err := c.PutFile(t.Context(), k.who, intake.FileResult, name, content); err == nil {
			t.Error("it was kept")
		}
	}
	if got := summaries(t, c, runA); strings.Contains(got, "File kept") {
		t.Error(got)
	}
}
