// Command aviary-verify checks one export file of an Aviary run, without Aviary, a daemon or a
// network. It reads the file and writes nothing but its answer.
package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"maps"
	"os"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/go/record"
)

// The exit codes of `aviary verify`.
const (
	exitPassed   = 0
	exitUsage    = 64
	exitUnproven = 65
	exitFailed   = 70
)

// maxFile is the largest file that is read. The whole file is held in memory.
const maxFile = 1 << 30

func main() { os.Exit(run(os.Args[1:], os.Stdout, os.Stderr, maxFile)) }

// keyIDs is an option that can be given more than once.
type keyIDs []string

func (k *keyIDs) String() string { return strings.Join(*k, " ") }

func (k *keyIDs) Set(id string) error {
	*k = append(*k, id)
	return nil
}

const usage = `aviary-verify checks an export file of an Aviary run, or of the log of a service.

  aviary-verify [--policy hybrid|pq] [--key <id>]... --file <path>

  --file <path>    the export file, made by ` + "`aviary run export`" + `
  --key <id>       a key id you expect; repeat for each. The file must name exactly these keys
  --policy <name>  hybrid (default) asks for both signatures of a seal, pq for ML-DSA-87 alone

The file brings its own keys along. So a good answer means nothing until you have compared the key ids
with the ones of the sender (` + "`aviary log keys`" + `), or have named them with --key.

The last line has the result. The exit status is 0 when the file passes, 65 when it says that the run
was deleted, or that its first records are gone, and nothing proves that, 70 when it does not pass, and 64 for a wrong command line.
`

// print writes text whose lines hold no control characters: everything from the file goes through
// record.Show first. An error of the writer ends the program with exitFailed.
type printer struct {
	w   io.Writer
	err error
}

func (p *printer) line(format string, args ...any) {
	if p.err == nil {
		_, p.err = fmt.Fprintf(p.w, format+"\n", args...)
	}
}

func run(args []string, stdout, stderr io.Writer, limit int64) int {
	complaint := printer{w: stderr}
	flags := flag.NewFlagSet("aviary-verify", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	file := flags.String("file", "", "")
	policy := flags.String("policy", string(record.PolicyHybrid), "")
	var named keyIDs
	flags.Var(&named, "key", "")
	err := flags.Parse(args)
	switch {
	case errors.Is(err, flag.ErrHelp):
		out := printer{w: stdout}
		out.line("%s", strings.TrimSuffix(usage, "\n"))
		return exitPassed
	case err != nil:
		complaint.line("aviary-verify: %s", record.Show(err.Error()))
		return exitUsage
	case !record.SealPolicy(*policy).Known():
		complaint.line("aviary-verify: --policy is hybrid or pq.")
		return exitUsage
	case *file == "" || flags.NArg() > 0:
		complaint.line("aviary-verify: give one file with --file. --help explains it.")
		return exitUsage
	}
	shown := `"` + record.Show(*file) + `"`
	data, err := read(*file, limit)
	if err != nil {
		complaint.line("aviary-verify: cannot read %s: %s.", shown, record.Show(err.Error()))
		return exitFailed
	}
	export, err := record.ReadExport(data)
	if err != nil {
		complaint.line("aviary-verify: %s is %s", shown, record.Show(err.Error()))
		return exitFailed
	}
	verdict := export.Verify(record.SealPolicy(*policy))
	keys := keysNotCompared
	if len(named) > 0 {
		keys = keysOthers
		if export.KeysAre(named...) {
			keys = keysNamed
		}
	}
	out := printer{w: stdout}
	report(&out, export, verdict)
	status, result := answer(verdict, keys, len(export.KeyIDs) <= maxShown)
	out.line("%s %s: %s", subject(export), record.Quote(export.RunID), result)
	if out.err != nil {
		return exitFailed
	}
	return status
}

// read takes a whole file of at most limit bytes. A pipe or a device could go on for ever.
func read(path string, limit int64) ([]byte, error) {
	info, err := os.Stat(path)
	if err != nil {
		return nil, reason(err)
	}
	if !info.Mode().IsRegular() {
		return nil, errors.New("it is no ordinary file")
	}
	file, err := os.Open(path)
	if err != nil {
		return nil, reason(err)
	}
	defer func() { _ = file.Close() }()
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil {
		return nil, reason(err)
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("it has more than %d bytes", limit)
	}
	return data, nil
}

// reason takes the path out of an error, which the message has already.
func reason(err error) error {
	var at *os.PathError
	if errors.As(err, &at) {
		return at.Err
	}
	return err
}

// maxShown is how many entries of a list are printed, so that the file cannot push the rest away.
const maxShown = 20

func subject(export *record.Export) string {
	if export.Schema == record.SchemaService {
		return "Stream of a service"
	}
	return "Run"
}

// report prints everything but the result. Section 11 of the contract says how: a text of the file
// stands in quotes, cut, and never at the beginning of a line.
func report(out *printer, export *record.Export, verdict record.Verdict) {
	out.line("%s %s", subject(export), record.Quote(export.RunID))
	if !record.IsRunID(export.RunID) {
		out.line("  note: this is not the id of a run")
	}
	through := "no record"
	if verdict.SealedThrough != nil {
		through = fmt.Sprintf("record %d", *verdict.SealedThrough)
	}
	word := "records"
	if verdict.Records == 1 {
		word = "record"
	}
	out.line("  %d %s, sealed through %s", verdict.Records, word, through)
	if verdict.From > 1 {
		out.line("  note: this is not the whole run. It was checked from record %d on, where the file says that it begins", verdict.From)
	}
	list(out, verdict.Faults, "fault: ", "kinds", func(f record.Fault) string { return describe(f) })
	list(out, verdict.Warnings, "warning: ", "kinds", func(f record.Fault) string { return describe(f) })
	list(out, slices.Sorted(maps.Keys(verdict.Losses)), "loss: ", "kinds", func(what string) string {
		return fmt.Sprintf("%s x %d", record.Quote(what), verdict.Losses[what])
	})
	if verdict.Relayed > 0 {
		out.line("  note: %d of them are relayed: the word of their source, up to the time in their seen_ts", verdict.Relayed)
	}
	if verdict.FailClosedOff {
		out.line("  note: the log was set to fail open (failClosed: false)")
	}
	claims(out, export.Claims)
	out.line("Keys in this file (compare with `aviary log keys`):")
	list(out, signersFirst(export.KeyIDs, verdict.SignedBy), "", "keys", func(id string) string {
		if verdict.SignedBy[id] {
			return id + " (signed a valid seal)"
		}
		return id + " (signed no valid seal)"
	})
	if len(export.KeyIDs) == 0 {
		out.line("  none")
	}
}

// signersFirst puts the keys that signed in front. Anybody can write more keys into a file, and they must not
// push away the ones that matter.
func signersFirst(ids []string, signed map[string]bool) []string {
	var first, rest []string
	for _, id := range ids {
		if signed[id] {
			first = append(first, id)
		} else {
			rest = append(rest, id)
		}
	}
	return append(first, rest...)
}

func list[T any](out *printer, all []T, begin, what string, text func(T) string) {
	for _, one := range all[:min(len(all), maxShown)] {
		out.line("  %s%s", begin, text(one))
	}
	if more := len(all) - maxShown; more > 0 {
		out.line("  %sand %d more %s", begin, more, what)
	}
}

// claims shows what the header says and nothing covers.
func claims(out *printer, c record.Claims) {
	if c.VerifiedAt != nil {
		out.line("  the header says: verified_at %s", record.Quote(*c.VerifiedAt))
	}
	if c.Warning != nil {
		out.line("  the header says: warning %s", record.Quote(*c.Warning))
	}
	if c.Faults != nil {
		out.line("  the header says: faults, %d in the list", *c.Faults)
	}
	if c.Damaged != nil {
		out.line("  the header says: damaged_records, %d in the list", *c.Damaged)
	}
	if c.Live {
		out.line("  note: the run was live when it was exported (the header says so)")
	}
}

// keyAnswer says whose the keys of the file are.
type keyAnswer int

const (
	keysNotCompared keyAnswer = iota
	keysNamed
	keysOthers
)

// answer gives the exit status and the words at the end of the last line. "ok" stands only where the keys
// were named. Whoever compares the ids by eye must know when he does not see them all.
func answer(verdict record.Verdict, keys keyAnswer, allShown bool) (int, string) {
	if !verdict.Passed() {
		return exitFailed, "FAILED"
	}
	status, words := exitPassed, "no fault, but nobody has compared the keys: they must be the sender's"
	if !allShown {
		words = "no fault, but nobody has compared the keys, and not all of them are shown: they must be the sender's"
	}
	switch keys {
	case keysNamed:
		words = "ok, the keys are the ones you named"
	case keysOthers:
		status, words = exitFailed, "seals check, but the keys are NOT the ones you named"
	case keysNotCompared:
	}
	switch {
	case verdict.Unproven():
		if status == exitPassed {
			status = exitUnproven
		}
		return status, "deleted, not proven (" + strings.TrimPrefix(words, "ok, ") + ")"
	case verdict.Deleted:
		return status, "deleted, its records are gone (" + words + ")"
	case verdict.From > 1:
		// Only the file says where it begins, so somebody can have cut a good one there.
		if status == exitPassed {
			status = exitUnproven
		}
		return status, fmt.Sprintf("only from record %d on (%s)", verdict.From, strings.TrimPrefix(words, "ok, "))
	}
	return status, words
}

func describe(fault record.Fault) string {
	text := string(fault.Kind)
	if fault.Seq != nil {
		text += fmt.Sprintf(" at record %d", *fault.Seq)
	}
	if fault.Entry != nil {
		text += fmt.Sprintf(" at installation entry %d", *fault.Entry)
	}
	// The words are of the program. Where a detail has a text of the file, it is in quotes already.
	text += ": " + record.Show(fault.Detail)
	if fault.Count > 1 {
		text += fmt.Sprintf(" (%d times)", fault.Count)
	}
	return text
}
