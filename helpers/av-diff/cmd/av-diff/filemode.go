package main

import (
	"encoding/json"
	"io"
	"os"
	"strings"
	"unicode/utf8"

	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/textdiff"
	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/tree"
	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/wire"
)

// recordRoom is what a hunk record may hold besides its lines.
const recordRoom = wire.MaxRecordBytes - 1024

// maxLineBytes bounds one line's text so that, even with every byte escaped as \u00XX, a
// hunk record holding it stays under the record limit. A longer line is cut and the end
// record says `truncated`.
const maxLineBytes = recordRoom / 6

// fileSide is one side of a file diff.
type fileSide struct {
	info    tree.Info
	hash    string
	content []byte
}

func readSide(dir, rel string) (fileSide, error) {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return fileSide{}, err
	}
	defer func() { _ = root.Close() }()
	in, err := tree.LstatPath(root, rel)
	if err != nil || in.Type != tree.Regular {
		return fileSide{info: in}, err
	}
	hash, content, err := tree.ReadRegular(root, rel, in, tree.MaxContentBytes)
	return fileSide{info: in, hash: hash, content: content}, err
}

func runFile(base, head string, stdin io.Reader, stdout, stderr io.Writer) int {
	q, err := wire.DecodeFileRequest(stdin)
	if err == nil {
		for part := range strings.SplitSeq(q.Path, "/") {
			if strings.EqualFold(part, ".git") {
				err = wire.ErrBadMessage
			}
		}
	}
	if err != nil {
		w := wire.NewWriter(stdout, wire.MaxRecordBytes)
		return finish(w, err, stderr)
	}
	w := wire.NewWriter(stdout, wire.MaxRecordBytes)
	timer := deadline(w, duration(wire.FileSeconds), wire.FileSeconds)
	defer timer.Stop()
	b, err := readSide(base, q.Path)
	if err != nil {
		return finish(w, err, stderr)
	}
	h, err := readSide(head, q.Path)
	if err != nil {
		return finish(w, err, stderr)
	}
	end := wire.End{Type: wire.TypeEnd, BaseHash: b.hash, HeadHash: h.hash}
	if b.info.Type == tree.Regular {
		end.BaseSize = &b.info.Size
	}
	if h.info.Type == tree.Regular {
		end.HeadSize = &h.info.Size
	}
	if end.Reason = notTextReason(b.info.Type, h.info.Type); end.Reason != "" {
		return finish(w, w.Write(end), stderr)
	}
	tooBig := (b.info.Type == tree.Regular && b.content == nil) ||
		(h.info.Type == tree.Regular && h.content == nil)
	if tooBig || textdiff.IsBinary(b.content) || textdiff.IsBinary(h.content) {
		end.Binary = true
		return finish(w, w.Write(end), stderr)
	}
	hunks, ok := textdiff.Diff(b.content, h.content)
	if !ok {
		end.Binary = true
		return finish(w, w.Write(end), stderr)
	}
	truncated, err := writeHunks(w, hunks)
	if err != nil {
		return finish(w, err, stderr)
	}
	end.Truncated = truncated
	return finish(w, w.Write(end), stderr)
}

// notTextReason names why no text diff is made, or "" when both sides are regular or absent
// and at least one is present.
func notTextReason(b, h tree.Type) string {
	switch {
	case b == tree.Symlink || h == tree.Symlink:
		return wire.EntrySymlink
	case b == tree.Special || h == tree.Special:
		return wire.EntrySpecial
	case b == tree.Dir || h == tree.Dir:
		return "folder"
	case b == tree.Absent && h == tree.Absent:
		return "absent"
	}
	return ""
}

// writeHunks writes the hunks, split so that no record passes the record limit, and stops
// at the file diff limit of H6. It reports whether anything was cut.
func writeHunks(w *wire.Writer, hunks []textdiff.Hunk) (bool, error) {
	total, truncated := 0, false
	for _, h := range hunks {
		baseAt, headAt := h.BaseStart, h.HeadStart
		if h.BaseLines == 0 {
			baseAt++
		}
		if h.HeadLines == 0 {
			headAt++
		}
		cur := wire.Hunk{Type: wire.TypeHunk, BaseStart: baseAt, HeadStart: headAt}
		size := 0
		flush := func() error {
			if len(cur.Lines) == 0 {
				return nil
			}
			if cur.BaseLines == 0 {
				cur.BaseStart--
			}
			if cur.HeadLines == 0 {
				cur.HeadStart--
			}
			total += size
			err := w.Write(cur)
			cur = wire.Hunk{Type: wire.TypeHunk, BaseStart: baseAt, HeadStart: headAt}
			size = 0
			return err
		}
		for _, l := range h.Lines {
			text := l.Text
			if len(text) > maxLineBytes {
				text, truncated = cutUTF8(text, maxLineBytes), true
			}
			line := wire.Line{Op: string(rune(l.Kind)), Text: text}
			enc, err := json.Marshal(line)
			if err != nil {
				return truncated, err
			}
			if total+size+len(enc) > wire.MaxFileDiffBytes {
				return true, flush()
			}
			if size+len(enc)+1 > recordRoom {
				if err := flush(); err != nil {
					return truncated, err
				}
			}
			cur.Lines = append(cur.Lines, line)
			size += len(enc) + 1
			switch l.Kind {
			case '-':
				cur.BaseLines++
				baseAt++
			case '+':
				cur.HeadLines++
				headAt++
			default:
				cur.BaseLines++
				cur.HeadLines++
				baseAt++
				headAt++
			}
		}
		if err := flush(); err != nil {
			return truncated, err
		}
	}
	return truncated, nil
}

func cutUTF8(s string, n int) string {
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}
