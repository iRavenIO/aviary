// Command aviary-log-bench measures how fast a disk takes an Aviary log. It writes a log of its own into
// a new folder, with keys that it makes and forgets, checks it, and takes it away again.
package main

import (
	"cmp"
	"context"
	"crypto/rand"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/recordsqlite"
)

func main() {
	folder := flag.String("folder", ".", "a folder on the disk that is measured")
	length := flag.Duration("time", 3*time.Second, "how long each kind of write is measured")
	flag.Parse()
	if flag.NArg() > 0 || *length <= 0 {
		flag.Usage()
		os.Exit(2)
	}
	if err := measure(context.Background(), *folder, *length, []int{0, 300, 3000, 30000}, os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, "aviary-log-bench:", err)
		os.Exit(1)
	}
}

func newKeys() ([]record.Signer, error) {
	seed, number := make([]byte, 32), make([]byte, 48)
	_, _ = rand.Read(seed)
	_, _ = rand.Read(number)
	number[0] &= 0x7F // a key of P-384 is below the order of the curve
	first, err := record.NewSigner(record.AlgMLDSA87, seed)
	second, err2 := record.NewSigner(record.AlgECDSAP384, number)
	return []record.Signer{first, second}, errors.Join(err, err2)
}

// event has the size of an ordinary record of the network.
func event() record.Event {
	return record.Event{Kind: "net", Origin: "host.gateway", Trust: "host", Outcome: "ok",
		Summary: "GET api.example.com/v1/items 200",
		Attrs: record.ObjectValue(record.Field("host", record.TextValue("api.example.com")),
			record.Field("method", record.TextValue("GET")), record.Field("path", record.TextValue("/v1/items")),
			record.Field("status", record.WholeValue(200)), record.Field("responseBytes", record.WholeValue(4096)))}
}

// measure writes the numbers to out. A seal costs more the more records it has behind it, so it is
// measured over each of tails.
func measure(ctx context.Context, folder string, length time.Duration, tails []int, out io.Writer) (err error) {
	signers, err := newKeys()
	if err != nil {
		return err
	}
	folder, err = os.MkdirTemp(folder, "aviary-log-bench-")
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, os.RemoveAll(folder)) }()
	store, err := recordsqlite.Open(filepath.Join(folder, "log.db"))
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, store.Close()) }()
	var none, all *record.Writer
	keys := func() ([]record.Signer, error) { return signers, nil }
	if none, err = record.NewWriter(ctx, record.WriterOptions{Store: store, Keys: keys, SealEvery: 1 << 40}); err != nil {
		return err
	}
	if all, err = record.NewWriter(ctx, record.WriterOptions{Store: store, Keys: keys, SealEvery: 1}); err != nil {
		return err
	}
	const run = "run_01HZ0000000000000000000000"
	if err := all.NewRun(ctx, run); err != nil {
		return err
	}
	if _, err := all.Start(ctx, run, record.Start{HeartbeatSeconds: 60}, record.Actor{Kind: "system", VouchedBy: "cluster"}); err != nil {
		return err
	}

	for _, size := range []int{1, 100} {
		events := make([]record.Event, size)
		for i := range events {
			events[i] = event()
		}
		count, spent, err := repeat(length, func() error { _, err := none.Append(ctx, run, events...); return err })
		if err != nil {
			return err
		}
		fmt.Fprintf(out, "%3d records in a transaction: %7.0f records a second, %s a transaction\n",
			size, float64(count*size)/spent.Seconds(), each(spent, count))
	}
	if err := all.Seal(ctx, run); err != nil {
		return err
	}
	count, spent, err := repeat(length, func() error { _, err := none.Heartbeat(ctx, run); return err })
	if err != nil {
		return err
	}
	fmt.Fprintf(out, "a heartbeat with no seal: %s\n", each(spent, count))
	for _, behind := range tails {
		var total time.Duration
		const times = 5
		if err := all.Seal(ctx, run); err != nil {
			return err
		}
		for range times {
			events := make([]record.Event, 1000)
			for i := range events {
				events[i] = event()
			}
			for left := behind; left > 0; left -= len(events) {
				if _, err := none.Append(ctx, run, events[:min(left, len(events))]...); err != nil {
					return err
				}
			}
			begin := time.Now()
			if _, err := all.Heartbeat(ctx, run); err != nil {
				return err
			}
			total += time.Since(begin)
		}
		fmt.Fprintf(out, "a heartbeat with a seal over %5d records: %s\n", behind, each(total, times))
	}
	if _, err := all.End(ctx, run, record.End{State: "completed"}); err != nil {
		return err
	}
	begin := time.Now()
	verdict, err := all.Check(ctx, run)
	if err != nil {
		return err
	}
	if !verdict.Passed() {
		return fmt.Errorf("the log has faults: %v", verdict.Faults)
	}
	fmt.Fprintf(out, "the check of all %d records: %s\n", verdict.Records, time.Since(begin).Round(time.Millisecond))
	return nil
}

func each(spent time.Duration, count int) time.Duration {
	return (spent / time.Duration(cmp.Or(count, 1))).Round(10 * time.Microsecond)
}

func repeat(length time.Duration, f func() error) (int, time.Duration, error) {
	begin := time.Now()
	for count := 0; ; count++ {
		if spent := time.Since(begin); spent >= length {
			return count, spent, nil
		}
		if err := f(); err != nil {
			return count, 0, err
		}
	}
}
