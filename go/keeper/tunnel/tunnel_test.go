package tunnel

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
)

const patience = 20 * time.Second

// ends gives the guest's and the keeper's end of a link.
func ends(t *testing.T) (guest, keeper *link.Link) {
	t.Helper()
	gc, gp, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	kc, kp, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	if keeper, err = link.Keeper(link.Config{Identity: kc, Peer: gp}); err != nil {
		t.Fatal(err)
	}
	guest, err = link.Guest(link.Config{Identity: gc, Peer: kp}, func(context.Context) (net.Conn, error) {
		a, b := net.Pipe()
		go func() { _ = keeper.Attach(b) }()
		return a, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _, _ = guest.Close(), keeper.Close() })
	return guest, keeper
}

// open gives both ends of a new tunnel stream.
func open(t *testing.T, guest, keeper *link.Link) (near, far *link.Stream) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), patience)
	defer cancel()
	near, err := guest.OpenChannel(ctx, link.TunnelChannel, "")
	if err != nil {
		t.Fatal(err)
	}
	far, err = keeper.Accept(ctx, link.Frames)
	if err != nil {
		t.Fatal(err)
	}
	return near, far
}

func frame(mark byte, n int) []byte { return bytes.Repeat([]byte{mark}, n) }

func wait(t *testing.T, c <-chan error) error {
	t.Helper()
	select {
	case err := <-c:
		return err
	case <-time.After(patience):
		t.Fatal("it goes on")
	}
	return nil
}

type setup struct {
	guest, keeper *link.Link
	tunnel        *Tunnel
	// netstack is the helper's side. net.Pipe hands over each Write as one Read here, as the real socket does.
	netstack net.Conn
	run      chan error
}

func start(t *testing.T) *setup {
	t.Helper()
	a, b := net.Pipe()
	s := &setup{tunnel: New(a), netstack: b, run: make(chan error, 1)}
	s.guest, s.keeper = ends(t)
	go func() { s.run <- s.tunnel.Run() }()
	t.Cleanup(func() { _ = b.Close() })
	return s
}

func (s *setup) carry(far *link.Stream) chan error {
	c := make(chan error, 1)
	if err := s.tunnel.Take(far); err != nil {
		c <- err
		return c
	}
	go func() { c <- s.tunnel.Carry(far) }()
	return c
}

func (s *setup) fromGuest(t *testing.T) []byte {
	t.Helper()
	_ = s.netstack.SetReadDeadline(time.Now().Add(patience))
	buf := make([]byte, 4096)
	n, err := s.netstack.Read(buf)
	if err != nil {
		t.Fatal(err)
	}
	return buf[:n]
}

func TestPacketsBothWays(t *testing.T) {
	s := start(t)
	// Nobody is there for this one, and it does not come later.
	if _, err := s.netstack.Write(frame(1, 60)); err != nil {
		t.Fatal(err)
	}
	near, far := open(t, s.guest, s.keeper)
	over := s.carry(far)
	for _, n := range []int{link.MinPacket, link.MaxPacket} {
		if err := link.WritePacket(near, frame(2, n)); err != nil {
			t.Fatal(err)
		}
		if got := s.fromGuest(t); !bytes.Equal(got, frame(2, n)) {
			t.Errorf("the helper got %d bytes of %d", len(got), n)
		}
	}
	// The helper is trusted more than the guest, and still held to the length.
	for _, n := range []int{link.MinPacket - 1, link.MaxPacket + 1, 60} {
		if _, err := s.netstack.Write(frame(3, n)); err != nil {
			t.Fatal(err)
		}
	}
	if got, err := link.ReadPacket(near, make([]byte, link.MaxPacket)); err != nil || !bytes.Equal(got, frame(3, 60)) {
		t.Errorf("the guest got %d bytes, %v", len(got), err)
	}

	// Another stream takes over, and nothing of the old one gets through.
	near2, far2 := open(t, s.guest, s.keeper)
	over2 := s.carry(far2)
	if err := wait(t, over); !errors.Is(err, ErrReplaced) {
		t.Errorf("the first stream ended with %v", err)
	}
	_ = link.WritePacket(near, frame(4, 60))
	if err := link.WritePacket(near2, frame(5, 60)); err != nil {
		t.Fatal(err)
	}
	if got := s.fromGuest(t); got[0] != 5 {
		t.Errorf("packet %d", got[0])
	}
	_ = near2.CloseWrite()
	if err := wait(t, over2); err != io.EOF {
		t.Errorf("the second stream ended with %v", err)
	}
}

// A stream that is over does not push out the one that lives, however late it is offered.
func TestADeadStreamTakesNoPlace(t *testing.T) {
	s := start(t)
	dead, late := open(t, s.guest, s.keeper)
	near, far := open(t, s.guest, s.keeper)
	over := s.carry(far)
	dead.Reset(0)
	for until := time.Now().Add(patience); !late.Ended(); time.Sleep(time.Millisecond) {
		if time.Now().After(until) {
			t.Fatal("the reset did not come")
		}
	}
	if err := s.tunnel.Take(late); !errors.Is(err, ErrEnded) {
		t.Errorf("the dead stream: %v", err)
	}
	if err := link.WritePacket(near, frame(7, 60)); err != nil {
		t.Fatal(err)
	}
	if got := s.fromGuest(t); got[0] != 7 {
		t.Errorf("packet %d", got[0])
	}
	if _, err := s.netstack.Write(frame(8, 60)); err != nil {
		t.Fatal(err)
	}
	if got, err := link.ReadPacket(near, make([]byte, link.MaxPacket)); err != nil || got[0] != 8 {
		t.Errorf("the guest got %v, %v", got, err)
	}
	select {
	case err := <-over:
		t.Errorf("the live stream ended: %v", err)
	default:
	}
}

func TestAGuestThatBreaksTheRules(t *testing.T) {
	for name, b := range map[string][]byte{
		"too long":  append(binary.BigEndian.AppendUint16(nil, link.MaxPacket+1), frame(9, link.MaxPacket+1)...),
		"too short": append(binary.BigEndian.AppendUint16(nil, link.MinPacket-1), frame(9, link.MinPacket-1)...),
		"empty":     {0, 0},
		"cut off":   {0, 60, 9},
	} {
		t.Run(name, func(t *testing.T) {
			s := start(t)
			near, far := open(t, s.guest, s.keeper)
			over := s.carry(far)
			if _, err := near.Write(b); err != nil {
				t.Fatal(err)
			}
			_ = near.CloseWrite()
			if err := wait(t, over); !errors.Is(err, link.ErrChannel) {
				t.Errorf("it ended with %v", err)
			}
			_ = s.netstack.SetReadDeadline(time.Now().Add(20 * time.Millisecond))
			if n, err := s.netstack.Read(make([]byte, 4096)); err == nil {
				t.Errorf("the helper got %d bytes", n)
			}
		})
	}
}

func TestAHelperThatEnds(t *testing.T) {
	s := start(t)
	near, far := open(t, s.guest, s.keeper)
	over := s.carry(far)
	if err := link.WritePacket(near, frame(1, 60)); err != nil {
		t.Fatal(err)
	}
	s.fromGuest(t)
	_ = s.netstack.Close()
	if err := wait(t, s.run); err == nil {
		t.Error("the end of the helper is no error")
	}
	if err := wait(t, over); err == nil || errors.Is(err, link.ErrChannel) || errors.Is(err, ErrReplaced) {
		t.Errorf("the stream ended with %v", err)
	}
	if _, err := near.Read(make([]byte, 1)); err == nil {
		t.Error("the guest's stream goes on")
	}
	_, far = open(t, s.guest, s.keeper)
	if err := wait(t, s.carry(far)); err == nil {
		t.Error("a stream is carried without a helper")
	}
}
