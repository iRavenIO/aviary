// Package ignore reads the `.gitignore` files of a tree and `.git/info/exclude`
// and tells whether a path is ignored (ruling H14). It is parsed here, never by
// git: no git code runs.
//
// Grammar: comments, blank lines, `!`, a leading or trailing `/`, `*`, `?`,
// `[...]` (with `!` or `^` for negation, ranges, `[:class:]` and backslash
// escapes) and `**`; backslash escapes a character; trailing spaces are dropped
// unless escaped; matching is case sensitive and byte by byte.
//
// Precedence follows git: a `.gitignore` in a deeper folder wins over one in a
// shallower folder, which wins over `.git/info/exclude`; inside one file a
// later line wins over an earlier one. A path under an ignored folder is
// ignored, and no `!` line can re-include it. Global ignore files are not
// read.
package ignore

import (
	"bytes"
	"errors"
	"io"
	"io/fs"
	"path"
	"strings"
	"sync"
	"syscall"
)

const (
	// MaxFileBytes is the most read from one ignore file. Spec is silent on
	// what happens beyond it: the rest of the file, and a line cut by the
	// limit, are not read.
	MaxFileBytes = 1 << 20
	// MaxPatterns is the most patterns kept over all ignore files. Spec is
	// silent: patterns beyond it are dropped and Truncated reports it.
	MaxPatterns = 100000
	// maxPatternBytes drops a longer line. Spec is silent: a path is at most
	// 4 KiB (H6), and the bound keeps the cost of one match small.
	maxPatternBytes = 4096
)

// Matcher answers whether a path is ignored. It is safe for concurrent use.
type Matcher struct {
	lists     map[string]*list // by folder, "" for the root
	exclude   *list            // .git/info/exclude
	count     int
	truncated bool

	mu      sync.Mutex
	dirMemo map[string]bool
}

type list struct{ pats []pattern }

type pattern struct {
	neg, dirOnly, anchored bool
	comps                  []component
}

type component struct {
	starstar bool
	toks     []token
}

const (
	tLit byte = iota
	tAny
	tStar
	tSet
	tNever
)

type token struct {
	kind byte
	c    byte
	set  *charset
}

type charset struct {
	neg     bool
	ranges  [][2]byte
	classes []func(byte) bool
}

// Load reads every `.gitignore` in fsys (outside folders named `.git`) and
// `.git/info/exclude`. An ignore file that is a symlink or not a regular file
// is skipped. When fsys implements fs.ReadLinkFS, every part of the path is
// checked with Lstat so that no link is followed.
func Load(fsys fs.FS) (*Matcher, error) {
	m := &Matcher{lists: map[string]*list{}, dirMemo: map[string]bool{}}
	data, err := readIgnore(fsys, ".git/info/exclude")
	if err != nil {
		return nil, err
	}
	if data != nil {
		m.exclude = m.parse(data)
	}
	err = fs.WalkDir(fsys, ".", func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			if p != "." && d.Name() == ".git" {
				return fs.SkipDir
			}
			return nil
		}
		if d.Name() != ".gitignore" || !d.Type().IsRegular() {
			return nil
		}
		data, err := readIgnore(fsys, p)
		if err != nil || data == nil {
			return err
		}
		dir := path.Dir(p)
		if dir == "." {
			dir = ""
		}
		if l := m.parse(data); len(l.pats) > 0 {
			m.lists[dir] = l
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return m, nil
}

// Truncated reports whether patterns were dropped because of MaxPatterns.
func (m *Matcher) Truncated() bool { return m.truncated }

// readIgnore returns the content of an ignore file, at most MaxFileBytes, or
// nil when it is absent, a symlink, or not a regular file.
func readIgnore(fsys fs.FS, name string) ([]byte, error) {
	var linfo fs.FileInfo
	if rl, ok := fsys.(fs.ReadLinkFS); ok {
		parts := strings.Split(name, "/")
		for i := range parts {
			fi, err := rl.Lstat(strings.Join(parts[:i+1], "/"))
			if err != nil {
				if absent(err) {
					return nil, nil
				}
				return nil, err
			}
			last := i == len(parts)-1
			if (!last && !fi.IsDir()) || (last && !fi.Mode().IsRegular()) {
				return nil, nil
			}
			linfo = fi
		}
	}
	f, err := fsys.Open(name)
	if err != nil {
		if absent(err) {
			return nil, nil
		}
		return nil, err
	}
	defer func() { _ = f.Close() }()
	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !fi.Mode().IsRegular() || (linfo != nil && !sameFile(linfo, fi)) {
		return nil, nil
	}
	data, err := io.ReadAll(io.LimitReader(f, MaxFileBytes+1))
	if err != nil {
		return nil, err
	}
	if len(data) > MaxFileBytes {
		data = data[:MaxFileBytes]
		if i := bytes.LastIndexByte(data, '\n'); i >= 0 {
			data = data[:i+1]
		} else {
			data = data[:0]
		}
	}
	return data, nil
}

func absent(err error) bool {
	return errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR)
}

// sameFile compares device and inode when both infos carry them. Infos of
// other file systems (in memory, for tests) cannot be compared and pass.
func sameFile(a, b fs.FileInfo) bool {
	sa, ok1 := a.Sys().(*syscall.Stat_t)
	sb, ok2 := b.Sys().(*syscall.Stat_t)
	if !ok1 || !ok2 {
		return true
	}
	return sa.Dev == sb.Dev && sa.Ino == sb.Ino
}

func (m *Matcher) parse(data []byte) *list {
	l := &list{}
	data = bytes.TrimPrefix(data, []byte("\xEF\xBB\xBF"))
	for len(data) > 0 {
		line := data
		if i := bytes.IndexByte(data, '\n'); i >= 0 {
			line, data = data[:i], data[i+1:]
		} else {
			data = nil
		}
		p, ok := compile(string(line))
		if !ok {
			continue
		}
		if m.count >= MaxPatterns {
			m.truncated = true
			break
		}
		m.count++
		l.pats = append(l.pats, p)
	}
	return l
}

func compile(s string) (pattern, bool) {
	var p pattern
	s = strings.TrimSuffix(s, "\r")
	if len(s) > maxPatternBytes || s == "" || s[0] == '#' {
		return p, false
	}
	for strings.HasSuffix(s, " ") && !strings.HasSuffix(s, `\ `) {
		s = s[:len(s)-1]
	}
	if strings.HasPrefix(s, "!") {
		p.neg = true
		s = s[1:]
	}
	if strings.HasSuffix(s, "/") {
		p.dirOnly = true
		s = s[:len(s)-1]
	}
	if s == "" {
		return p, false
	}
	if strings.Contains(s, "/") {
		p.anchored = true
		s = strings.TrimPrefix(s, "/")
		if s == "" {
			return p, false
		}
		for _, c := range strings.Split(s, "/") {
			if c == "**" {
				p.comps = append(p.comps, component{starstar: true})
			} else {
				p.comps = append(p.comps, component{toks: tokens(c)})
			}
		}
	} else {
		p.comps = []component{{toks: tokens(s)}}
	}
	return p, true
}

// tokens compiles one path part of a pattern. A malformed bracket or a
// trailing backslash gives a token that never matches, as git's wildmatch
// does.
func tokens(s string) []token {
	var out []token
	for i := 0; i < len(s); {
		switch c := s[i]; c {
		case '\\':
			if i+1 >= len(s) {
				return []token{{kind: tNever}}
			}
			out = append(out, token{kind: tLit, c: s[i+1]})
			i += 2
		case '*':
			if len(out) == 0 || out[len(out)-1].kind != tStar {
				out = append(out, token{kind: tStar})
			}
			i++
		case '?':
			out = append(out, token{kind: tAny})
			i++
		case '[':
			set, n, ok := parseSet(s[i:])
			if !ok {
				return []token{{kind: tNever}}
			}
			out = append(out, token{kind: tSet, set: set})
			i += n
		default:
			out = append(out, token{kind: tLit, c: c})
			i++
		}
	}
	return out
}

var classes = map[string]func(byte) bool{
	"alnum":  func(c byte) bool { return isAlpha(c) || isDigit(c) },
	"alpha":  isAlpha,
	"blank":  func(c byte) bool { return c == ' ' || c == '\t' },
	"cntrl":  func(c byte) bool { return c < 0x20 || c == 0x7F },
	"digit":  isDigit,
	"graph":  func(c byte) bool { return c > 0x20 && c < 0x7F },
	"lower":  func(c byte) bool { return c >= 'a' && c <= 'z' },
	"print":  func(c byte) bool { return c >= 0x20 && c < 0x7F },
	"punct":  func(c byte) bool { return c > 0x20 && c < 0x7F && !isAlpha(c) && !isDigit(c) },
	"space":  func(c byte) bool { return c == ' ' || (c >= '\t' && c <= '\r') },
	"upper":  func(c byte) bool { return c >= 'A' && c <= 'Z' },
	"xdigit": func(c byte) bool { return isDigit(c) || (c|0x20 >= 'a' && c|0x20 <= 'f') },
}

func isAlpha(c byte) bool { return (c|0x20) >= 'a' && (c|0x20) <= 'z' }
func isDigit(c byte) bool { return c >= '0' && c <= '9' }

// parseSet parses a bracket expression at the start of s and returns it with
// its length in bytes.
func parseSet(s string) (*charset, int, bool) {
	set := &charset{}
	i := 1
	if i < len(s) && (s[i] == '!' || s[i] == '^') {
		set.neg = true
		i++
	}
	first := true
	for i < len(s) {
		c := s[i]
		if c == ']' && !first {
			return set, i + 1, true
		}
		first = false
		if c == '[' && i+1 < len(s) && s[i+1] == ':' {
			end := strings.Index(s[i+2:], ":]")
			if end < 0 {
				return nil, 0, false
			}
			fn, ok := classes[s[i+2:i+2+end]]
			if !ok {
				return nil, 0, false
			}
			set.classes = append(set.classes, fn)
			i += 2 + end + 2
			continue
		}
		if c == '\\' {
			i++
			if i >= len(s) {
				return nil, 0, false
			}
			c = s[i]
		}
		i++
		lo, hi := c, c
		if i+1 < len(s) && s[i] == '-' && s[i+1] != ']' {
			hi = s[i+1]
			i += 2
			if hi == '\\' {
				if i >= len(s) {
					return nil, 0, false
				}
				hi = s[i]
				i++
			}
		}
		set.ranges = append(set.ranges, [2]byte{lo, hi})
	}
	return nil, 0, false
}

func (t token) match(c byte) bool {
	switch t.kind {
	case tLit:
		return c == t.c
	case tAny:
		return true
	case tSet:
		in := false
		for _, r := range t.set.ranges {
			if c >= r[0] && c <= r[1] {
				in = true
				break
			}
		}
		for _, fn := range t.set.classes {
			if !in && fn(c) {
				in = true
			}
		}
		return in != t.set.neg
	}
	return false
}

// matchPart matches one path part (no slash) against tokens. It is the usual
// glob loop that remembers the last star, so its cost is at most the product
// of the two lengths.
func matchPart(toks []token, s string) bool {
	p, t, starP, starT := 0, 0, -1, 0
	for t < len(s) {
		if p < len(toks) {
			if toks[p].kind == tStar {
				starP, starT = p+1, t
				p++
				continue
			}
			if toks[p].match(s[t]) {
				p++
				t++
				continue
			}
		}
		if starP >= 0 {
			starT++
			p, t = starP, starT
			continue
		}
		return false
	}
	for p < len(toks) && toks[p].kind == tStar {
		p++
	}
	return p == len(toks)
}

// matchSeq matches path parts against pattern parts, where `**` matches zero
// or more parts. Same loop as matchPart, one level up.
func matchSeq(comps []component, parts []string) bool {
	p, t, starP, starT := 0, 0, -1, 0
	for t < len(parts) {
		if p < len(comps) {
			if comps[p].starstar {
				starP, starT = p+1, t
				p++
				continue
			}
			if matchPart(comps[p].toks, parts[t]) {
				p++
				t++
				continue
			}
		}
		if starP >= 0 {
			starT++
			p, t = starP, starT
			continue
		}
		return false
	}
	for p < len(comps) && comps[p].starstar {
		p++
	}
	return p == len(comps)
}

func (p *pattern) match(parts []string, isDir bool) bool {
	if p.dirOnly && !isDir {
		return false
	}
	if !p.anchored {
		return matchPart(p.comps[0].toks, parts[len(parts)-1])
	}
	n := len(p.comps)
	if n > 0 && p.comps[n-1].starstar {
		// A trailing `/**` matches what is inside, not the folder itself.
		head := p.comps[:n-1]
		for k := len(parts) - 1; k >= 0; k-- {
			if matchSeq(head, parts[:k]) {
				return true
			}
		}
		return false
	}
	return matchSeq(p.comps, parts)
}

// decide returns the verdict of the last matching line, or false, true when
// no line matches.
func (l *list) decide(parts []string, isDir bool) (ignored, found bool) {
	for i := len(l.pats) - 1; i >= 0; i-- {
		if l.pats[i].match(parts, isDir) {
			return !l.pats[i].neg, true
		}
	}
	return false, false
}

// Ignored reports whether path, relative to the tree root with `/` between
// parts, is ignored. isDir tells whether the path is a folder. A path under
// an ignored folder is always ignored. An empty, absolute or unclean path
// (with an empty, `.` or `..` part) is never ignored.
func (m *Matcher) Ignored(p string, isDir bool) bool {
	if m == nil || p == "" || p[0] == '/' {
		return false
	}
	parts := strings.Split(p, "/")
	for _, s := range parts {
		if s == "" || s == "." || s == ".." {
			return false
		}
	}
	off := 0
	for i := 0; i < len(parts)-1; i++ {
		off += len(parts[i])
		if m.dirIgnored(p[:off], parts[:i+1]) {
			return true
		}
		off++
	}
	return m.verdict(parts, isDir)
}

func (m *Matcher) dirIgnored(key string, parts []string) bool {
	m.mu.Lock()
	v, ok := m.dirMemo[key]
	m.mu.Unlock()
	if ok {
		return v
	}
	v = m.verdict(parts, true)
	m.mu.Lock()
	m.dirMemo[key] = v
	m.mu.Unlock()
	return v
}

// verdict applies the ignore files that hold this path, deepest first, then
// `.git/info/exclude`. It does not look at the parent folders.
func (m *Matcher) verdict(parts []string, isDir bool) bool {
	for depth := len(parts) - 1; depth >= 0; depth-- {
		l := m.lists[strings.Join(parts[:depth], "/")]
		if l == nil {
			continue
		}
		if v, ok := l.decide(parts[depth:], isDir); ok {
			return v
		}
	}
	if m.exclude != nil {
		if v, ok := m.exclude.decide(parts, isDir); ok {
			return v
		}
	}
	return false
}
