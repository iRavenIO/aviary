//go:build unix

package podfiles

import (
	"bufio"
	"context"
	"errors"
	"io"

	"github.com/iRavenIO/aviary/go/files/live"
	"github.com/iRavenIO/aviary/go/link"
)

// Serve reads one request from in, does it and writes the answer to out. It is the whole work of a process that
// has the rights of the program and no other. It gives the exit status. When in ends, nobody waits any more for
// what it does, and it takes back what it can.
//
// live says that programs still change the files. A file that grows while it is read, such as a log, is then sent as long
// as it was when the list was made. One that shrinks or goes away still ends the answer.
func Serve(in io.Reader, out io.Writer, live bool) int { return serve(in, out, nil, live) }

func serve(in io.Reader, out io.Writer, gitMore []string, live bool) int {
	w := bufio.NewWriterSize(out, 64<<10)
	err := answer(bufio.NewReaderSize(in, 64<<10), w, gitMore, live)
	if errors.Is(err, errLive) {
		return 1
	}
	if err != nil {
		err = link.WriteMessage(w, Failure(err))
	}
	if w.Flush() != nil || err != nil {
		return 1
	}
	return 0
}

func answer(in io.Reader, out io.Writer, gitMore []string, running bool) error {
	m, err := link.ReadMessage(in, link.FilesChannel, link.KeeperSide)
	if err != nil {
		return err
	}
	switch m := m.(type) {
	case link.Put:
		if err := put(m, in); err != nil {
			return err
		}
		return link.WriteMessage(out, link.Done{})
	case link.Get:
		return get(m, out, running)
	case link.Clone:
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		go func() {
			_, _ = io.Copy(io.Discard, in)
			cancel()
		}()
		return clone(ctx, m, out, gitMore)
	case link.Live:
		box := live.Box{Dir: m.Path, Phase: m.Phase}
		if err := box.Serve(context.Background(), &twoWays{in, out}); err != nil {
			return errLive
		}
		return nil
	}
	return fail(link.FailedRefused, "a request that is not for this process")
}

// errLive says that a live folder came to no good end. The stream has no room for a message of the link then.
var errLive = errors.New("podfiles: the live folder broke off")

// twoWays is the input and the output of this process as one stream.
type twoWays struct {
	io.Reader
	out io.Writer
}

func (t *twoWays) Write(b []byte) (int, error) {
	n, err := t.out.Write(b)
	if w, is := t.out.(*bufio.Writer); is && err == nil {
		err = w.Flush()
	}
	return n, err
}

func (*twoWays) Close() error { return nil }
