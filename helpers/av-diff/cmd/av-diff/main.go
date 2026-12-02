// Command av-diff compares a baseline tree with a checkpoint tree (plan rulings H5, H6).
//
//	av-diff tree --base <dir> --head <dir>   start message on stdin, change records out
//	av-diff file --base <dir> --head <dir>   file request on stdin, hunk records out
//
// It reads only. No code path starts a process, opens a network socket or writes a file.
// Exit status: 0 done, 1 failed, 2 bad use or bad message, 3 a limit of H6 was passed.
package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"time"

	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/hidden"
	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/secretfile"
	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/textdiff"
	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/tree"
	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/wire"
)

const (
	exitOK     = 0
	exitFailed = 1
	exitUsage  = 2
	exitLimit  = 3
)

// exit ends the process when a time limit passes. Tests replace it.
var exit = os.Exit

func main() {
	os.Exit(run(os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

func checks() tree.Checks {
	return tree.Checks{
		IsBinary:   textdiff.IsBinary,
		TextHidden: hidden.InText,
		NameHidden: hidden.InName,
		HoldsToken: secretfile.HoldsToken,
		LoadIgnore: loadIgnore,
	}
}

func run(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) == 0 || (args[0] != "tree" && args[0] != "file") {
		_, _ = fmt.Fprintln(stderr, "usage: av-diff tree|file --base <dir> --head <dir>")
		return exitUsage
	}
	fl := flag.NewFlagSet("av-diff "+args[0], flag.ContinueOnError)
	fl.SetOutput(stderr)
	base := fl.String("base", "", "baseline folder")
	head := fl.String("head", "", "checkpoint folder")
	if err := fl.Parse(args[1:]); err != nil || fl.NArg() != 0 || *base == "" || *head == "" {
		_, _ = fmt.Fprintln(stderr, "av-diff: --base and --head are required, and nothing else")
		return exitUsage
	}
	if args[0] == "tree" {
		return runTree(*base, *head, stdin, stdout, stderr)
	}
	return runFile(*base, *head, stdin, stdout, stderr)
}

// deadline writes a time limit record and ends the process when d passes.
func deadline(w *wire.Writer, d time.Duration, seconds int) *time.Timer {
	return time.AfterFunc(d, func() {
		if ok, _ := w.Abort(wire.Limit{Limit: wire.LimitTime, Max: seconds}); ok {
			exit(exitLimit)
		}
	})
}

// testDuration shortens the time limits in tests.
var (
	durMu        sync.Mutex
	testDuration time.Duration
)

func duration(seconds int) time.Duration {
	durMu.Lock()
	defer durMu.Unlock()
	if testDuration != 0 {
		return testDuration
	}
	return time.Duration(seconds) * time.Second
}

// finish turns an error into the exit status, writing a limit record when one was passed.
func finish(w *wire.Writer, err error, stderr io.Writer) int {
	if err == nil {
		if ok, ferr := w.Close(); !ok {
			return exitLimit // the time limit closed the output first
		} else if ferr != nil {
			_, _ = fmt.Fprintln(stderr, "av-diff: write:", ferr)
			return exitFailed
		}
		return exitOK
	}
	if le, ok := tree.IsLimit(err); ok {
		_, _ = w.Abort(wire.Limit{Limit: le.Limit, Max: le.Max})
		return exitLimit
	}
	if ok, _ := w.Close(); !ok {
		return exitLimit
	}
	// The message names no path: paths are untrusted and may hold control characters.
	_, _ = fmt.Fprintln(stderr, "av-diff:", safeMessage(err))
	if errors.Is(err, wire.ErrBadMessage) {
		return exitUsage
	}
	return exitFailed
}

func safeMessage(err error) string {
	if errors.Is(err, tree.ErrChanged) {
		return tree.ErrChanged.Error()
	}
	return strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7F || (r >= 0x80 && r < 0xA0) {
			return '?'
		}
		return r
	}, err.Error())
}

func runTree(base, head string, stdin io.Reader, stdout, stderr io.Writer) int {
	start, err := wire.DecodeStart(stdin)
	if err != nil {
		_, _ = fmt.Fprintln(stderr, "av-diff:", safeMessage(err))
		return exitUsage
	}
	limits := start.Limits.Effective()
	w := wire.NewWriter(stdout, limits.MaxRecordBytes)
	timer := deadline(w, duration(limits.TreeSeconds), limits.TreeSeconds)
	defer timer.Stop()
	changes, sum, err := tree.Compare(tree.Options{Base: base, Head: head, Start: start, Checks: checks()})
	if err != nil {
		return finish(w, err, stderr)
	}
	for _, ch := range changes {
		if err := w.Write(ch); err != nil {
			return finish(w, err, stderr)
		}
	}
	return finish(w, w.Write(sum), stderr)
}
