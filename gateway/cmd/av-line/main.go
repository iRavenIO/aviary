// Command av-line is the end of the Mac line in the keeper pod of a run (docs/adr/0025-the-mac-line.md). It makes the key
// that the Mac of the person checks, takes the connections that the keeper passes on, and tells the keeper whether the line
// stands. It has no other key, opens no connection and reads no file.
package main

import (
	"context"
	"crypto/ecdsa"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"regexp"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/nodump"
	"github.com/iRavenIO/aviary/gateway/internal/pairsock"
	"github.com/iRavenIO/aviary/gateway/internal/passfd"
	"github.com/iRavenIO/aviary/gateway/internal/podmode"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
	"github.com/iRavenIO/aviary/go/line"
	"github.com/iRavenIO/aviary/go/link"
)

const (
	name = "av-line"
	// mostConns are the connections of the Mac at one time. A link has two lanes, and a new pair may come before the old one
	// is known to be dead.
	mostConns = 4
	// mostAsks are the connections on which the keeper asks. The line has its own limit for each channel.
	mostAsks = 32
	// nameWait is how long a connection may take to say which link it belongs to.
	nameWait = 10 * time.Second
	// callWait is how long a call to the model waits for the line. It is less than the ten minutes after which av-proxy gives
	// the call up, so that none is made for a program that has its answer already.
	callWait  = 9 * time.Minute
	callPause = 200 * time.Millisecond
)

var version = "0.0.0"

func main() {
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr, sig))
}

func run(args []string, stdout, stderr io.Writer, sig <-chan os.Signal) int {
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.SetOutput(stderr)
	shown := fs.Bool("version", false, "print the name and version")
	pod := podmode.Register(fs, pairsock.Line)
	err := fs.Parse(args)
	if err == nil && fs.NArg() != 0 {
		err = errors.New("unexpected arguments")
	}
	if err == nil && *shown {
		_, _ = fmt.Fprintln(stdout, name+" "+version)
		return 0
	}
	if err == nil {
		err = pod.Check(fs)
	}
	if err == nil && !pod.On() {
		err = errors.New("it runs in a keeper pod only")
	}
	if err != nil {
		_, _ = fmt.Fprintln(stderr, name+":", err)
		return 2
	}
	log := slog.New(slog.NewJSONHandler(stderr, nil)).With("component", name)
	if err := nodump.Set(); err != nil {
		log.Error("failed", "reason", err.Error())
		return 1
	}
	set, err := pod.StartSignal(sig)
	if errors.Is(err, podmode.ErrStopped) {
		return 0
	}
	if err != nil {
		log.Error("failed", "reason", err.Error())
		return 1
	}
	control, records, streams := set.Take(pairsock.Keeper, pairsock.Control), set.Take(pairsock.Keeper, pairsock.Records), set.Take(pairsock.Keeper, pairsock.Streams)
	calls := set.Take(pairsock.Injector, pairsock.Streams)
	go func() {
		<-sig
		_ = control.Close()
	}()
	if err := serve(control, records, streams, calls); err != nil {
		log.Error("failed", "reason", err.Error())
		return 1
	}
	return 0
}

// serve holds the line until the control channel ends, which is the end of the run.
func serve(control io.ReadCloser, records io.WriteCloser, streams, calls *net.UnixConn) error {
	defer func() { _, _, _, _ = control.Close(), records.Close(), streams.Close(), calls.Close() }()
	in, out := wire.NewReader(control), wire.NewWriter(records)
	m, err := wire.ReadMessage(in, wire.ControlChannel)
	if errors.Is(err, io.EOF) || errors.Is(err, net.ErrClosed) {
		return nil
	}
	if err != nil {
		return err
	}
	if _, stop := m.(wire.Stop); stop {
		return nil
	}
	cfg, ok := m.(wire.LineConfig)
	if !ok {
		return fmt.Errorf("the first message is %s", m.Type())
	}
	pin, err := base64.StdEncoding.DecodeString(cfg.Pin)
	if err != nil || len(pin) != len(link.Pin{}) {
		return errors.New("the pin of the Mac has another length")
	}
	own, _, err := link.NewIdentity()
	if err != nil {
		return err
	}
	public, err := own.Leaf.PublicKey.(*ecdsa.PublicKey).Bytes()
	if err != nil {
		return err
	}
	var allowed []line.Channel
	for _, c := range cfg.Channels {
		allowed = append(allowed, line.Channel(c))
	}
	// The newest state is enough, and the line never waits for the keeper.
	states := make(chan bool, 1)
	gateway, err := line.NewGateway(own, link.Pin(pin), allowed, func(up bool) {
		select {
		case <-states:
		default:
		}
		states <- up
	})
	if err != nil {
		return err
	}
	defer gateway.End()
	if err := wire.WriteMessage(out, wire.LineKey{Public: base64.StdEncoding.EncodeToString(public[1:])}); err != nil {
		return err
	}
	ctx, stop := context.WithCancelCause(context.Background())
	defer stop(nil)
	go func() {
		// Only the stop follows the first message. The end of the channel is the end of the run too.
		m, err := wire.ReadMessage(in, wire.ControlChannel)
		_, end := m.(wire.Stop)
		switch {
		case err == nil && end:
			stop(nil)
		case err == nil:
			stop(fmt.Errorf("an unexpected message %s", m.Type()))
		case errors.Is(err, io.EOF), errors.Is(err, net.ErrClosed):
			stop(nil)
		default:
			stop(err)
		}
	}()
	go func() { stop(take(ctx, streams, gateway)) }()
	go func() { stop(takeCalls(ctx, calls, gateway)) }()
	for {
		select {
		case <-ctx.Done():
			if err := context.Cause(ctx); !errors.Is(err, context.Canceled) {
				return err
			}
			return nil
		case up := <-states:
			if err := wire.WriteMessage(out, wire.LineState{Up: up}); err != nil {
				return err
			}
		}
	}
}

// take gives each connection that the keeper passes on to the line: one of the Mac, or one on which the keeper asks the Mac. The
// keeper closes the channel at the end of the run.
func take(ctx context.Context, streams *net.UnixConn, gateway *line.Gateway) error {
	all, macs := make(chan struct{}, mostConns+mostAsks), make(chan struct{}, mostConns)
	for {
		c, err := next(streams)
		if c == nil {
			return err
		}
		free := room(all)
		if free == nil { // the keeper lets no more through, so this is a race at most
			_ = c.Close()
			continue
		}
		go func() {
			head, err := headOf(c)
			name := strings.TrimRight(head, " ")
			switch {
			case err != nil:
			case slices.Contains([]line.Channel{line.Sign, line.Files}, line.Channel(name)):
				ask(ctx, c, gateway, line.Channel(name))
			case linkName.MatchString(head):
				if mac := room(macs); mac != nil {
					// An error closes the connection. The Mac sees that and comes again.
					_ = gateway.Attach(&held{Conn: c, gone: func() { mac(); free() }}, head)
					return
				}
			}
			_ = c.Close()
			free()
		}()
	}
}

// next gives the next connection that another part hands over. nil: there are no more.
func next(streams *net.UnixConn) (net.Conn, error) {
	for {
		f, err := passfd.Receive(streams)
		if errors.Is(err, io.EOF) || errors.Is(err, net.ErrClosed) {
			return nil, nil
		}
		if err != nil {
			return nil, err
		}
		c, err := net.FileConn(f)
		_ = f.Close()
		if err == nil {
			return c, nil
		}
	}
}

// takeCalls gives each connection of the injector to the Mac as a call to the model. The line can be away then: a call waits
// for it, so that the program of the run finds no error, and only then it is made.
func takeCalls(ctx context.Context, calls *net.UnixConn, gateway *line.Gateway) error {
	all := make(chan struct{}, mostAsks)
	for {
		c, err := next(calls)
		if c == nil {
			return err
		}
		free := room(all)
		if free == nil {
			_ = c.Close()
			continue
		}
		go func() {
			defer free()
			defer func() { _ = c.Close() }()
			for end := time.Now().Add(callWait); !gateway.Up() && time.Now().Before(end); {
				select {
				case <-ctx.Done():
					return
				case <-time.After(callPause):
				}
			}
			ask(ctx, c, gateway, line.Model)
		}()
	}
}

// room takes a place, and returns what gives it free again. nil: there is none.
func room(places chan struct{}) (free func()) {
	select {
	case places <- struct{}{}:
		return func() { <-places }
	default:
		return nil
	}
}

// ask carries one request of the keeper to the Mac, and the answer back. A connection that ends without a byte was not asked, or
// has no answer: the line is down, or it broke.
func ask(ctx context.Context, c net.Conn, gateway *line.Gateway, on line.Channel) {
	r, err := gateway.Ask(ctx, on)
	if err != nil {
		return
	}
	defer func() { _ = r.Close() }()
	go func() {
		// The end of the keeper's side goes on to the Mac. A fault of it takes the request back.
		if _, err := io.Copy(r, c); err != nil || r.CloseWrite() != nil {
			r.Fail()
		}
	}()
	_, _ = io.Copy(c, r)
}

// held gives its place free when it is closed.
type held struct {
	net.Conn
	once sync.Once
	gone func()
}

func (h *held) Close() error {
	h.once.Do(h.gone)
	return h.Conn.Close()
}

var linkName = regexp.MustCompile(`^[A-Z2-7]{26}$`)

// headOf reads the first line of a connection, which says what it is for. It takes no byte more.
func headOf(c net.Conn) (string, error) {
	_ = c.SetReadDeadline(time.Now().Add(nameWait))
	first := make([]byte, wire.LineHeadBytes)
	if _, err := io.ReadFull(c, first); err != nil {
		return "", err
	}
	head, good := strings.CutSuffix(string(first), "\n")
	if !good {
		return "", errors.New("no first line")
	}
	return head, c.SetReadDeadline(time.Time{})
}
