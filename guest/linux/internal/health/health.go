// Package health holds the guest's integrity check of amendment B14: it
// compares checksums of loaded system files over time and watches the kernel
// log. The loop exists only in a guest built with the tag aviary_health
// (ruling R10). Without the tag Start does nothing.
package health

import (
	"fmt"
	"io"
	"sync"
	"time"
)

// Kinds of report.
const (
	KindChecksum = "checksum" // a watched file changed or cannot be read
	KindKernel   = "kernel"   // a kernel message that points to a fault
)

// Report is one finding.
type Report struct {
	Kind   string
	Detail string
	Time   time.Time
}

func (r Report) String() string {
	return fmt.Sprintf("aviary-health %s: %s", r.Kind, r.Detail)
}

// Reporter receives findings. The guest wires one that writes to the console
// and one that sends an event on the events channel (task 15).
type Reporter interface {
	Report(Report)
}

// ReporterFunc turns a function into a Reporter.
type ReporterFunc func(Report)

// Report calls f.
func (f ReporterFunc) Report(r Report) { f(r) }

// Console writes every report as one line to w, for example the console
// device. It is safe for concurrent use.
func Console(w io.Writer) Reporter {
	var mu sync.Mutex
	return ReporterFunc(func(r Report) {
		mu.Lock()
		defer mu.Unlock()
		_, _ = fmt.Fprintln(w, r.String())
	})
}

// Multi sends every report to each reporter, in order.
func Multi(rs ...Reporter) Reporter {
	return ReporterFunc(func(r Report) {
		for _, x := range rs {
			x.Report(r)
		}
	})
}

// Config tunes the loop.
type Config struct {
	// Root stands for "/". Empty means "/".
	Root string
	// Files are the paths to watch, as seen in the guest. A path may hold
	// glob characters. Empty means DefaultFiles.
	Files []string
	// Interval is the time between two checks. Zero means DefaultInterval.
	Interval time.Duration
	// Kernel is the stream of kernel messages in the /dev/kmsg format. Nil
	// means Root/dev/kmsg. If it is an io.Closer, stop closes it.
	Kernel io.Reader
	// Reporter receives the findings. It must not be nil.
	Reporter Reporter
}

// DefaultInterval is "every few seconds" of the plan.
const DefaultInterval = 5 * time.Second

// DefaultFiles are the system libraries every process loads, plus the guest
// binary. Spec is silent on the list; B14 says "loaded system files". A short
// list keeps the cost of a check small.
var DefaultFiles = []string{
	"/usr/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1",
	"/usr/lib/aarch64-linux-gnu/libc.so.6",
	"/usr/lib/aarch64-linux-gnu/libm.so.6",
	"/usr/lib/aarch64-linux-gnu/libgcc_s.so.1",
	"/usr/lib/aarch64-linux-gnu/libstdc++.so.6",
	"/usr/lib/aarch64-linux-gnu/libz.so.1",
	"/usr/lib/aarch64-linux-gnu/libssl.so.3",
	"/usr/lib/aarch64-linux-gnu/libcrypto.so.3",
	"/usr/lib/aarch64-linux-gnu/libsystemd.so.0",
	"/usr/lib/systemd/systemd",
	"/usr/bin/bash",
	"/usr/local/libexec/aviary-guest",
}
