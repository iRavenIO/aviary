//go:build unix

package podfiles

import (
	"bufio"
	"context"
	"io"

	"github.com/iRavenIO/aviary/go/link"
)

// Serve reads one request from in, does it and writes the answer to out. It is the whole work of a process that
// has the rights of the program and no other. It gives the exit status. When in ends, nobody waits any more for
// what it does, and it takes back what it can.
func Serve(in io.Reader, out io.Writer) int { return serve(in, out, nil) }

func serve(in io.Reader, out io.Writer, gitMore []string) int {
	w := bufio.NewWriterSize(out, 64<<10)
	err := answer(bufio.NewReaderSize(in, 64<<10), w, gitMore)
	if err != nil {
		err = link.WriteMessage(w, Failure(err))
	}
	if w.Flush() != nil || err != nil {
		return 1
	}
	return 0
}

func answer(in io.Reader, out io.Writer, gitMore []string) error {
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
		return get(m, out)
	case link.Clone:
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		go func() {
			_, _ = io.Copy(io.Discard, in)
			cancel()
		}()
		return clone(ctx, m, out, gitMore)
	}
	return fail(link.FailedRefused, "a request that is not for this process")
}
