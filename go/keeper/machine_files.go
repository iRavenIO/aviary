package keeper

import (
	"context"
	"crypto/sha512"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/url"
	"path"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/files/archive"
	"github.com/iRavenIO/aviary/go/keeper/files"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const (
	// cloneTime is how long the guest itself gives a clone.
	cloneTime = 30 * time.Minute
	// mostNamed is how many bytes the names of files take at most in the record of a clone. A record has at most 32,768 in all.
	mostNamed = 16 << 10
	// mostUnread is how many names the record of a result has of what it left out.
	mostUnread = 20
)

// machineFiles does what a run asks for with files: the inputs, the base and the result. Each request to the guest has
// an id of its own and a limit of time. What the guest says is not believed: an error that is link.ErrChannel means
// that it broke the protocol, and the link has ended then.
type machineFiles struct {
	link *link.Link
	// dir is a folder of the keeper with room for the unpacked files or for the result.
	dir    string
	limits run.Limits
	unpack archive.Most

	last atomic.Int64
}

// newMachineFiles is for one link. unpacked is how many bytes of files an archive may hold, 0 for the most that the
// link takes.
func newMachineFiles(l *link.Link, dir string, limits run.Limits, unpacked int64) *machineFiles {
	most := archive.DefaultMost()
	if unpacked > 0 {
		most.Bytes = min(most.Bytes, unpacked)
	}
	return &machineFiles{link: l, dir: dir, limits: limits, unpack: most}
}

func (f *machineFiles) id() string { return fmt.Sprintf("f-%d", f.last.Add(1)) }

// Put gives an archive of files to the workspace. The record says what crossed.
func (f *machineFiles) Put(ctx context.Context, r io.Reader) (run.Record, error) {
	ctx, cancel := context.WithTimeout(ctx, f.limits.Start)
	defer cancel()
	spool, err := archive.NewSpool(f.dir, f.unpack.Bytes)
	if err != nil {
		return run.Record{}, err
	}
	defer func() { _ = spool.Close() }()
	sum := sha512.New384()
	tree, err := archive.Unpack(ctx, io.TeeReader(r, sum), spool, f.unpack)
	switch {
	case errors.Is(err, archive.ErrTooLarge):
		return run.Record{}, refusedInput(run.TooLarge, "The unpacked files are larger than the limit.", err)
	case errors.Is(err, archive.ErrArchive):
		return run.Record{}, refusedInput(run.InvalidRequest, "The archive holds something that is not taken, or cannot be read.", err)
	case err != nil:
		return run.Record{}, err
	}
	// What stands behind the end of the archive crossed too.
	if _, err := io.Copy(sum, r); err != nil {
		return run.Record{}, err
	}
	err = files.Put(ctx, f.link, f.id(), DefaultDir, tree, func(e link.Entry) (io.ReadCloser, error) {
		s, err := spool.Open(e.Path)
		return io.NopCloser(s), err
	})
	if err != nil {
		return run.Record{}, fmt.Errorf("keeper: the files could not be put into the machine: %w", err)
	}
	return moved("upload", "Files came into the run", map[string]any{
		"files": count(tree), "bytes": tree.Bytes, "digest": "sha384:" + hex.EncodeToString(sum.Sum(nil)),
	}), nil
}

func count(t *link.Tree) int64 {
	n := int64(0)
	for _, e := range t.Entries {
		if e.Kind == link.FileEntry {
			n++
		}
	}
	return n
}

// moved is a record of files that came in (record contract, 7.2).
func moved(via, summary string, attrs map[string]any) run.Record {
	attrs["act"], attrs["direction"], attrs["via"], attrs["path"] = "move", "in", via, DefaultDir
	return run.Record{Kind: "file", Outcome: "ok", Summary: summary, Attrs: attrs}
}

func refusedInput(code run.Code, message string, why error) error {
	return errors.Join(&run.Error{Code: code, Message: message, Details: map[string]any{"member": "inputs.files"}}, why)
}

// Clone lets the machine clone a repository into the workspace. With a commit, any other is a failure. The record
// has where it came from and which files match the patterns of files that often hold secrets.
func (f *machineFiles) Clone(ctx context.Context, in run.FilesInput) (run.Record, error) {
	if in.KubernetesSecret != nil { // the gateway adds the login; whoever asks here has not taken its name away
		return run.Record{}, &run.Error{
			Code: run.NotOffered, Message: "The machine is not told of a login for a clone.",
			Details: map[string]any{"member": "inputs.files.kubernetes_secret", "reason": "The gateway adds it."},
		}
	}
	ctx, cancel := context.WithTimeout(ctx, min(f.limits.Start, cloneTime))
	defer cancel()
	got, named, err := files.Clone(ctx, f.link, f.id(), link.Clone{
		Path: DefaultDir, URL: in.URL, Ref: in.Ref, Commit: in.Commit, Depth: in.Depth, Exclude: in.Exclude,
	})
	var said *link.FailedError
	switch {
	case errors.As(err, &said):
		// Whether it was a missing sign-in is only in the guest's text, which decides nothing. So the message names
		// all that it can be.
		message := "The machine could not clone the repository: its address or ref is wrong, or it needs a sign-in " +
			"that the run does not have or that the server refused."
		if in.Commit != "" {
			message = "The machine could not clone the repository: its address or ref is wrong, the commit that was asked for " +
				"is not there, or it needs a sign-in that the run does not have or that the server refused."
		}
		return run.Record{}, refusedInput(run.InvalidRequest, message, fmt.Errorf("keeper: the machine says %+.512q", said.Failed.Error))
	case err != nil:
		return run.Record{}, fmt.Errorf("keeper: the clone: %w", err)
	}
	attrs := map[string]any{"url": withoutUser(in.URL), "commit": got.Commit, "excludedCount": int64(got.Excluded)}
	told := []string{"commit"}
	if in.Ref != "" {
		attrs["ref"] = in.Ref
	}
	names := make([]string, 0, len(named))
	for _, n := range named {
		names = append(names, n.Path)
	}
	b, err := json.Marshal(names) // as the log writes them: a name can take six times its length there
	if err != nil {
		return run.Record{}, err
	}
	switch {
	case got.NoList:
		attrs["listOmitted"] = "too-many"
	case len(b) > mostNamed:
		attrs["listOmitted"] = "too-large" // not a cut list, which would look whole
	default:
		attrs["excluded"] = names
		told = append(told, "excluded")
	}
	attrs["fromGuest"] = append(told, "excludedCount")
	return moved("clone", "The machine cloned a repository", attrs), nil
}

// withoutUser takes the name and the password out of an address, and what stands behind the path. No request with
// one gets this far; the log is not the place to find out that one did.
func withoutUser(address string) string {
	u, err := url.Parse(address)
	if err != nil {
		return ""
	}
	return (&url.URL{Scheme: u.Scheme, Host: u.Host, Path: u.Path}).String()
}

// Base lets the machine keep the workspace as it is now. The changes and the patch are the difference from it. It
// comes after the inputs and before the first program, and only once.
func (f *machineFiles) Base(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, f.limits.Start)
	defer cancel()
	if err := files.Base(ctx, f.link, f.id(), DefaultDir); err != nil {
		return fmt.Errorf("keeper: the base: %w", err)
	}
	return nil
}

// Collect streams each part that was asked for to put. Before the last byte came nothing of a part is known to be right:
// the reader of a part that fails gives an error in place of its end, and put keeps nothing then. So each part is on the
// disk once, there where put writes it. A part that fails does not take the others with it: the error names each one
// that is missing. It has the meaning of run.Guest. The record, if it has a kind, names what the machine left out
// of a part because it could not take it.
func (f *machineFiles) Collect(ctx context.Context, want run.ResultRequest, put func(run.PartName, io.Reader) error) (run.Record, error) {
	ctx, cancel := context.WithTimeout(ctx, f.limits.Collect)
	defer cancel()
	var all error
	left := map[string]bool{}
	unread := func(path string) { left[path] = true }
	part := func(name run.PartName, get func(context.Context, io.Writer) error) {
		if err := f.part(ctx, name, get, put); err != nil {
			all = errors.Join(all, fmt.Errorf("keeper: the part %s: %w", name, err))
		}
	}
	if want.Changes != nil && *want.Changes {
		part(run.PartPatch, func(ctx context.Context, w io.Writer) error {
			return files.Patch(ctx, f.link, f.id(), f.limits.ResultBytes, w)
		})
		part(run.PartChanges, func(ctx context.Context, w io.Writer) error { return f.changes(ctx, f.limits.ResultBytes, w, unread) })
	}
	if len(want.Outputs) > 0 {
		missing := error(nil)
		part(run.PartOutputs, func(ctx context.Context, w io.Writer) (err error) {
			missing, err = f.outputs(ctx, want.Outputs, w, unread)
			return err
		})
		all = errors.Join(all, missing)
	}
	return leftOut(left), all
}

// checkpoint streams the changes until now to put, in the form of the part `changes`. What the machine could not take is
// told at the end of the run and not here.
func (f *machineFiles) checkpoint(ctx context.Context, put func(run.PartName, io.Reader) error) error {
	ctx, cancel := context.WithTimeout(ctx, f.limits.Collect)
	defer cancel()
	return f.part(ctx, run.PartChanges, func(ctx context.Context, w io.Writer) error {
		return f.changes(ctx, min(f.limits.ResultBytes, intake.MaxCheckpoint), w, func(string) {})
	}, put)
}

// leftOut is the record of what a result does not hold: how many, and the first names. No name, no record.
func leftOut(left map[string]bool) run.Record {
	if len(left) == 0 {
		return run.Record{}
	}
	names, size := []string{}, 0
	for _, p := range slices.Sorted(maps.Keys(left)) {
		b, _ := json.Marshal(p) // as the log writes it
		if size += len(b) + 1; len(names) == mostUnread || size > mostNamed {
			break
		}
		names = append(names, p)
	}
	return run.Record{
		Kind: "system", Outcome: "error", Summary: "The result leaves out files that the machine could not take",
		Attrs: map[string]any{
			"act": "move", "direction": "out", "via": "result", "path": DefaultDir,
			"unread": names, "unreadCount": len(left), "fromGuest": []string{"unread", "unreadCount"},
		},
	}
}

func (f *machineFiles) part(ctx context.Context, name run.PartName, get func(context.Context, io.Writer) error, put func(run.PartName, io.Reader) error) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	r, w := io.Pipe()
	got := make(chan error, 1)
	go func() {
		err := get(ctx, w)
		_ = w.CloseWithError(err) // without an error put sees the end
		got <- err
	}()
	kept := put(name, r)
	if kept != nil {
		cancel() // nobody takes the rest
	}
	_ = r.CloseWithError(errors.Join(errNotTaken, kept))
	if err := <-got; err != nil && (kept == nil || !errors.Is(err, errNotTaken) && ctx.Err() == nil) {
		return err
	}
	return kept
}

var errNotTaken = errors.New("keeper: the rest of the part is not taken")

// packer writes the trees of the machine into one archive while they come.
type packer struct {
	to   *archive.Writer
	left int64 // of the bytes of files
	any  bool  // something was written
}

// take gives the files of one tree the names that as makes.
func (p *packer) take(as func(link.Entry) string, begin func(*link.Tree) error) files.Take {
	var rest []link.Entry
	return files.Take{
		Begin: func(t *link.Tree) error {
			rest = t.Entries
			p.left -= t.Bytes
			if err := begin(t); err != nil {
				return err
			}
			return p.others(&rest, as)
		},
		File: func(e link.Entry, r io.Reader) error {
			p.any = true
			if err := p.to.Entry(as(e), e, r); err != nil {
				return err
			}
			rest = rest[1:]
			return p.others(&rest, as)
		},
	}
}

// others writes what stands before the next file.
func (p *packer) others(rest *[]link.Entry, as func(link.Entry) string) error {
	for ; len(*rest) > 0 && (*rest)[0].Kind != link.FileEntry; *rest = (*rest)[1:] {
		if e := (*rest)[0]; e.Kind != link.DeletedEntry {
			p.any = true
			if err := p.to.Entry(as(e), e, nil); err != nil {
				return err
			}
		}
	}
	return nil
}

// changes writes the paths that are gone in deleted.json, and the changed files under files/.
func (f *machineFiles) changes(ctx context.Context, most int64, w io.Writer, unread func(path string)) error {
	a := archive.NewWriter(w)
	p := packer{to: a}
	err := files.Changes(ctx, f.link, f.id(), most, p.take(func(e link.Entry) string { return "files/" + e.Path }, func(t *link.Tree) error {
		for _, n := range t.Notes {
			unread(n.Path)
		}
		gone := []string{}
		for _, e := range t.Entries {
			if e.Kind == link.DeletedEntry {
				gone = append(gone, e.Path)
			}
		}
		slices.Sort(gone)
		b, err := json.Marshal(gone)
		if err != nil {
			return err
		}
		return a.Entry("deleted.json", link.Entry{Kind: link.FileEntry, Size: int64(len(b))}, strings.NewReader(string(b)))
	}))
	if err != nil {
		return err
	}
	return a.Close()
}

// outputs fetches each named file or folder. In the archive it has its path in the machine, without the first slash.
// One that is not there is missing and does not spoil the rest.
func (f *machineFiles) outputs(ctx context.Context, want []string, w io.Writer, unread func(path string)) (missing, err error) {
	a := archive.NewWriter(w)
	p := packer{to: a, left: f.limits.ResultBytes}
	for _, asked := range apart(want) {
		// For a single file the list has its name alone. So has a folder with only a file of the folder's own name.
		inside, err := f.there(ctx, path.Join(asked, path.Base(asked)))
		if err != nil {
			return missing, err
		}
		above := asked
		p.any = false
		err = files.Get(ctx, f.link, f.id(), link.Get{Path: asked, MaxBytes: max(p.left, 1)}, p.take(
			func(e link.Entry) string { return strings.TrimPrefix(path.Join(above, e.Path), "/") },
			func(t *link.Tree) error {
				if e := t.Entries; !inside && len(e) == 1 && e[0].Kind == link.FileEntry && e[0].Path == path.Base(asked) {
					above = path.Dir(asked)
				}
				for _, n := range t.Notes {
					unread(strings.TrimPrefix(path.Join(above, n.Path), "/"))
				}
				return nil
			}))
		var said *link.FailedError
		if errors.As(err, &said) && !p.any {
			missing = errors.Join(missing, fmt.Errorf("keeper: an output could not be taken: %s", said.Code))
			continue
		}
		if err != nil {
			return missing, err // a file that broke off is in the archive already
		}
	}
	return missing, a.Close()
}

// there says whether the machine has something at p.
func (f *machineFiles) there(ctx context.Context, p string) (bool, error) {
	err := files.Get(ctx, f.link, f.id(), link.Get{Path: p, MaxBytes: 1}, files.Take{
		Begin: func(*link.Tree) error { return nil },
		File:  func(_ link.Entry, r io.Reader) error { _, err := io.Copy(io.Discard, r); return err },
	})
	var said *link.FailedError
	if errors.As(err, &said) {
		return said.Code == link.FailedTooLarge, nil
	}
	return err == nil, err
}

// apart leaves out a path that comes twice or stands below another one, since the archive would hold it twice.
func apart(want []string) []string {
	var all []string
	for _, p := range want {
		all = append(all, path.Clean(p))
	}
	slices.Sort(all)
	all = slices.Compact(all)
	whole := slices.Clone(all)
	return slices.DeleteFunc(all, func(p string) bool {
		return slices.ContainsFunc(whole, func(o string) bool { return p != o && strings.HasPrefix(p, strings.TrimSuffix(o, "/")+"/") })
	})
}
