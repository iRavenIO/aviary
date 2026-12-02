// Package textdiff makes line diffs of two file versions (ruling H16).
//
// The input is untrusted: it is written by the agent inside the VM. The diff
// therefore has hard bounds on memory and time:
//
//   - Each side may hold at most MaxSide bytes and MaxLines lines. Over either
//     bound, Diff answers "not a text diff" like for a binary file.
//   - The algorithm is the linear-space Myers variant (middle snake, divide and
//     conquer). Its arrays are bounded by MaxEditDistance, not by the input.
//   - When the edit distance passes MaxEditDistance, or the work passes
//     maxWork steps, Diff stops searching and reports the changed middle part
//     as "every base line removed, every head line added". The result is still
//     exact (applying it to base gives head); it is only less minimal.
package textdiff

import (
	"bytes"
	"hash/maphash"
)

const (
	// Context is the number of unchanged lines shown around a change.
	Context = 3
	// BinarySniff is how many leading bytes IsBinary looks at.
	BinarySniff = 8 << 10
	// MaxSide is the largest side, in bytes, that gets a text diff.
	// Spec is silent: "50 MB" is read as 50 MiB.
	MaxSide = 50 << 20
	// MaxLines is the largest number of lines per side that gets a text diff.
	// Spec is silent: it bounds the memory of a 50 MiB file made of very short
	// lines (each line costs about 40 bytes of index and output).
	MaxLines = 4 << 20
	// MaxEditDistance is the largest number of removed plus added lines, after
	// the common start and end are taken off, for which a minimal diff is
	// searched. Over it Diff falls back to "everything removed, everything
	// added" for the middle part. The search costs at most about
	// MaxEditDistance squared steps, which is well under a second.
	MaxEditDistance = 8192
	// maxWork bounds the steps (diagonals visited, lines compared, 64-byte
	// blocks of line content compared) of the search, for inputs whose lines
	// repeat so much that the snakes get long.
	maxWork = 64 << 20
)

// Line is one line of a hunk. Kind is ' ' for context, '-' for a base line
// that was removed and '+' for a head line that was added. Text holds the line
// with its ending "\n" when it has one; the last line of a file may have none.
type Line struct {
	Kind byte
	Text string
}

// Hunk is one block of a unified diff. The numbers follow the unified diff
// format: lines count from 1, and when a side has no lines in the hunk its
// start is the number of the line before the hunk (0 at the top of the file).
type Hunk struct {
	BaseStart, BaseLines int
	HeadStart, HeadLines int
	Lines                []Line
}

// IsBinary reports whether b holds a NUL byte in its first BinarySniff bytes.
func IsBinary(b []byte) bool {
	if len(b) > BinarySniff {
		b = b[:BinarySniff]
	}
	return bytes.IndexByte(b, 0) >= 0
}

// Diff returns the hunks that turn base into head, with Context lines of
// context. The bool is false, and the hunks nil, when either side is binary or
// over MaxSide or MaxLines; the caller then reports "binary changed". Equal
// sides give no hunks and true.
func Diff(base, head []byte) ([]Hunk, bool) {
	if len(base) > MaxSide || len(head) > MaxSide || IsBinary(base) || IsBinary(head) {
		return nil, false
	}
	a, ok := splitLines(base)
	if !ok {
		return nil, false
	}
	b, ok := splitLines(head)
	if !ok {
		return nil, false
	}
	if bytes.Equal(base, head) {
		return nil, true
	}
	seed := maphash.MakeSeed()
	a.hashAll(seed)
	b.hashAll(seed)
	d := &differ{a: a, b: b}
	blocks := d.run()
	return makeHunks(a, b, blocks), true
}

// side is one version of the file, split into lines.
type side struct {
	data   []byte
	text   string   // data as one string; each Line.Text is a slice of it
	starts []int32  // starts[i] is the offset of line i; starts[n] = len(data)
	hashes []uint64 // hash of each line
}

func (s *side) n() int { return len(s.starts) - 1 }

func (s *side) line(i int) []byte { return s.data[s.starts[i]:s.starts[i+1]] }

func (s *side) str(i int) string { return s.text[s.starts[i]:s.starts[i+1]] }

func splitLines(data []byte) (*side, bool) {
	n := bytes.Count(data, []byte{'\n'})
	if len(data) > 0 && data[len(data)-1] != '\n' {
		n++
	}
	if n > MaxLines {
		return nil, false
	}
	s := &side{data: data, starts: make([]int32, 0, n+1)}
	off := 0
	for off < len(data) {
		s.starts = append(s.starts, int32(off))
		i := bytes.IndexByte(data[off:], '\n')
		if i < 0 {
			off = len(data)
		} else {
			off += i + 1
		}
	}
	s.starts = append(s.starts, int32(len(data)))
	return s, true
}

func (s *side) hashAll(seed maphash.Seed) {
	s.text = string(s.data)
	s.hashes = make([]uint64, s.n())
	for i := range s.hashes {
		s.hashes[i] = maphash.Bytes(seed, s.line(i))
	}
}

// block is a run of changes: base lines [a0, a1) are replaced by head lines
// [b0, b1). Either range may be empty, not both.
type block struct{ a0, a1, b0, b1 int }

type differ struct {
	a, b    *side
	blocks  []block
	work    int64
	aborted bool
	v1, v2  []int
}

// maxHalf is the largest D of one search direction. The middle snake of a
// problem with edit distance D is found at D/2 rounded up.
const maxHalf = MaxEditDistance / 2

func (d *differ) eq(i, j int) bool {
	if d.a.hashes[i] != d.b.hashes[j] {
		d.work++
		return false
	}
	la, lb := d.a.line(i), d.b.line(j)
	d.work += 1 + int64(len(la))/64
	return bytes.Equal(la, lb)
}

func (d *differ) run() []block {
	n, m := d.a.n(), d.b.n()
	// Common start and end are cheap to take off and bound the fallback.
	lo := 0
	for lo < n && lo < m && bytes.Equal(d.a.line(lo), d.b.line(lo)) {
		lo++
	}
	ah, bh := n, m
	for ah > lo && bh > lo && bytes.Equal(d.a.line(ah-1), d.b.line(bh-1)) {
		ah--
		bh--
	}
	if (ah-lo)+(bh-lo) > 0 {
		d.v1 = make([]int, 2*maxHalf+4)
		d.v2 = make([]int, 2*maxHalf+4)
		d.compare(lo, ah, lo, bh)
	}
	if d.aborted {
		return []block{{lo, ah, lo, bh}}
	}
	return d.blocks
}

func (d *differ) emit(a0, a1, b0, b1 int) {
	if a0 == a1 && b0 == b1 {
		return
	}
	if k := len(d.blocks) - 1; k >= 0 && d.blocks[k].a1 == a0 && d.blocks[k].b1 == b0 {
		d.blocks[k].a1, d.blocks[k].b1 = a1, b1
		return
	}
	d.blocks = append(d.blocks, block{a0, a1, b0, b1})
}

// compare diffs base lines [aLo, aHi) against head lines [bLo, bHi) and emits
// the change blocks in order. Recursion depth is about log2 of the edit
// distance, since each split halves it.
func (d *differ) compare(aLo, aHi, bLo, bHi int) {
	if d.aborted {
		return
	}
	for aLo < aHi && bLo < bHi && d.eq(aLo, bLo) {
		aLo++
		bLo++
	}
	for aLo < aHi && bLo < bHi && d.eq(aHi-1, bHi-1) {
		aHi--
		bHi--
	}
	if aLo == aHi || bLo == bHi {
		d.emit(aLo, aHi, bLo, bHi)
		return
	}
	x, y, ok := d.bisect(aLo, aHi, bLo, bHi)
	if d.aborted {
		return
	}
	n, m := aHi-aLo, bHi-bLo
	if !ok || (x == 0 && y == 0) || (x == n && y == m) {
		// No common line, or a split that would not make progress: the
		// range is a plain replacement, which is always a correct answer.
		d.emit(aLo, aHi, bLo, bHi)
		return
	}
	d.compare(aLo, aLo+x, bLo, bLo+y)
	d.compare(aLo+x, aHi, bLo+y, bHi)
}

// bisect finds the middle snake of the range and returns the split point
// relative to (aLo, bLo). ok is false when the range has no common line. It
// sets d.aborted when the edit distance or the work passes its bound.
func (d *differ) bisect(aLo, aHi, bLo, bHi int) (int, int, bool) {
	n, m := aHi-aLo, bHi-bLo
	maxD := (n + m + 1) / 2
	limit := maxD
	if limit > maxHalf+1 {
		limit = maxHalf + 1
	}
	vOff := limit
	vLen := 2*limit + 2
	v1, v2 := d.v1[:vLen], d.v2[:vLen]
	for i := range v1 {
		v1[i] = -1
		v2[i] = -1
	}
	v1[vOff+1] = 0
	v2[vOff+1] = 0
	delta := n - m
	front := delta%2 != 0
	k1start, k1end, k2start, k2end := 0, 0, 0, 0
	for dd := 0; dd < limit; dd++ {
		if d.work > maxWork {
			d.aborted = true
			return 0, 0, false
		}
		for k1 := -dd + k1start; k1 <= dd-k1end; k1 += 2 {
			d.work++
			if d.work > maxWork {
				d.aborted = true
				return 0, 0, false
			}
			i := vOff + k1
			var x1 int
			if k1 == -dd || (k1 != dd && v1[i-1] < v1[i+1]) {
				x1 = v1[i+1]
			} else {
				x1 = v1[i-1] + 1
			}
			y1 := x1 - k1
			for x1 < n && y1 < m && d.eq(aLo+x1, bLo+y1) {
				x1++
				y1++
			}
			v1[i] = x1
			switch {
			case x1 > n:
				k1end += 2
			case y1 > m:
				k1start += 2
			case front:
				j := vOff + delta - k1
				if j >= 0 && j < vLen && v2[j] != -1 && x1 >= n-v2[j] {
					return x1, y1, true
				}
			}
		}
		for k2 := -dd + k2start; k2 <= dd-k2end; k2 += 2 {
			d.work++
			if d.work > maxWork {
				d.aborted = true
				return 0, 0, false
			}
			i := vOff + k2
			var x2 int
			if k2 == -dd || (k2 != dd && v2[i-1] < v2[i+1]) {
				x2 = v2[i+1]
			} else {
				x2 = v2[i-1] + 1
			}
			y2 := x2 - k2
			for x2 < n && y2 < m && d.eq(aHi-1-x2, bHi-1-y2) {
				x2++
				y2++
			}
			v2[i] = x2
			switch {
			case x2 > n:
				k2end += 2
			case y2 > m:
				k2start += 2
			case !front:
				j := vOff + delta - k2
				if j >= 0 && j < vLen && v1[j] != -1 {
					x1 := v1[j]
					y1 := vOff + x1 - j
					if x1 >= n-x2 {
						return x1, y1, true
					}
				}
			}
		}
	}
	if maxD > limit {
		d.aborted = true
	}
	return 0, 0, false
}

// makeHunks groups change blocks into hunks with Context lines around them.
func makeHunks(a, b *side, blocks []block) []Hunk {
	var hunks []Hunk
	n, m := a.n(), b.n()
	for i := 0; i < len(blocks); {
		j := i
		for j+1 < len(blocks) && blocks[j+1].a0-blocks[j].a1 <= 2*Context {
			j++
		}
		first, last := blocks[i], blocks[j]
		pre := min(Context, first.a0)
		post := min(Context, n-last.a1, m-last.b1)
		a0, b0 := first.a0-pre, first.b0-pre
		a1, b1 := last.a1+post, last.b1+post
		h := Hunk{BaseLines: a1 - a0, HeadLines: b1 - b0}
		h.Lines = make([]Line, 0, (a1-a0)+(last.b1-first.b0)+1)
		pos := a0
		for k := i; k <= j; k++ {
			bl := blocks[k]
			for ; pos < bl.a0; pos++ {
				h.Lines = append(h.Lines, Line{' ', a.str(pos)})
			}
			for p := bl.a0; p < bl.a1; p++ {
				h.Lines = append(h.Lines, Line{'-', a.str(p)})
			}
			for p := bl.b0; p < bl.b1; p++ {
				h.Lines = append(h.Lines, Line{'+', b.str(p)})
			}
			pos = bl.a1
		}
		for ; pos < a1; pos++ {
			h.Lines = append(h.Lines, Line{' ', a.str(pos)})
		}
		h.BaseStart = a0
		if h.BaseLines > 0 {
			h.BaseStart++
		}
		h.HeadStart = b0
		if h.HeadLines > 0 {
			h.HeadStart++
		}
		hunks = append(hunks, h)
		i = j + 1
	}
	return hunks
}
