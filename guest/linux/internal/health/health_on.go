//go:build aviary_health

package health

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// Enabled tells whether this guest was built with the health loop.
const Enabled = true

// kernelPatterns are lower-case fragments of kernel messages that report a
// fault. Spec is silent on the list. It covers what spike 1 saw: an illegal
// instruction in a process and a kernel oops.
var kernelPatterns = []string{
	"oops",
	"kernel panic",
	"bug:",
	"unable to handle",
	"call trace:",
	"illegal instruction",
	"unhandled signal",
	"segfault at",
	"general protection",
	"i/o error",
	"ext4-fs error",
	"blocked for more than",
}

// Start takes the baseline checksums, then checks them every Interval and
// reads the kernel log. It returns when the baseline is done. stop ends the
// loop and waits for the checksum goroutine.
func Start(ctx context.Context, cfg Config) (func(), error) {
	if cfg.Reporter == nil {
		return nil, errors.New("health: no reporter")
	}
	root := cfg.Root
	if root == "" {
		root = "/"
	}
	interval := cfg.Interval
	if interval <= 0 {
		interval = DefaultInterval
	}
	patterns := cfg.Files
	if len(patterns) == 0 {
		patterns = DefaultFiles
	}

	// One reporter call at a time, from either goroutine.
	var repMu sync.Mutex
	report := func(kind, detail string) {
		repMu.Lock()
		defer repMu.Unlock()
		cfg.Reporter.Report(Report{Kind: kind, Detail: detail, Time: time.Now()})
	}

	realRoot, err := filepath.EvalSymlinks(root)
	if err != nil {
		return nil, fmt.Errorf("health: %w", err)
	}
	w := &watcher{root: root, realRoot: realRoot, base: map[string]string{}, reported: map[string]string{}, report: report}
	for _, p := range patterns {
		w.add(p)
	}
	if len(w.base) == 0 {
		return nil, errors.New("health: none of the watched files exist")
	}

	kernel := cfg.Kernel
	if kernel == nil {
		f, err := os.Open(filepath.Join(root, "dev/kmsg"))
		if err != nil {
			return nil, fmt.Errorf("health: open kernel log: %w", err)
		}
		kernel = f
	}

	ctx, cancel := context.WithCancel(ctx)
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		t := time.NewTicker(interval)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				w.check()
			}
		}
	}()
	// The kernel reader can sit in a blocking read, so stop does not wait for
	// it; closing the stream ends it.
	go watchKernel(ctx, kernel, report)

	return func() {
		cancel()
		if c, ok := kernel.(io.Closer); ok {
			_ = c.Close()
		}
		wg.Wait()
	}, nil
}

type watcher struct {
	root     string
	realRoot string            // root with links resolved, to name files as the guest sees them
	base     map[string]string // real path -> sha256 at start
	reported map[string]string // real path -> the value last reported
	report   func(kind, detail string)
}

// add resolves one pattern and records the baseline of each file it matches.
// Links are resolved, so /lib and /usr/lib do not count a file twice.
func (w *watcher) add(pattern string) {
	matches, _ := filepath.Glob(filepath.Join(w.root, filepath.FromSlash(pattern)))
	for _, m := range matches {
		resolved, err := filepath.EvalSymlinks(m)
		if err != nil {
			continue
		}
		if _, dup := w.base[resolved]; dup {
			continue
		}
		sum, err := sumFile(resolved)
		if err != nil {
			continue
		}
		w.base[resolved] = sum
	}
}

func (w *watcher) check() {
	for p, want := range w.base {
		got, err := sumFile(p)
		state := got
		if err != nil {
			state = "unreadable: " + err.Error()
		}
		switch {
		case err == nil && got == want:
			delete(w.reported, p)
		case w.reported[p] != state:
			w.reported[p] = state
			name := "/" + filepath.ToSlash(strings.TrimPrefix(strings.TrimPrefix(p, w.realRoot), "/"))
			if err != nil {
				w.report(KindChecksum, fmt.Sprintf("%s: %s", name, state))
			} else {
				w.report(KindChecksum, fmt.Sprintf("%s: sha256 changed from %s to %s", name, want, got))
			}
		}
	}
}

func sumFile(p string) (string, error) {
	f, err := os.Open(p)
	if err != nil {
		return "", err
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// watchKernel reads /dev/kmsg lines: "priority,sequence,time,flags;text".
// Lines that start with a space continue the previous message and are skipped.
func watchKernel(ctx context.Context, r io.Reader, report func(kind, detail string)) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64<<10), 1<<20)
	for sc.Scan() {
		if ctx.Err() != nil {
			return
		}
		line := sc.Text()
		if strings.HasPrefix(line, " ") {
			continue
		}
		if i := strings.IndexByte(line, ';'); i >= 0 {
			line = line[i+1:]
		}
		low := strings.ToLower(line)
		for _, p := range kernelPatterns {
			if strings.Contains(low, p) {
				report(KindKernel, line)
				break
			}
		}
	}
}
