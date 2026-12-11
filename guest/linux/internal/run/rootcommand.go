package run

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"unicode"
	"unicode/utf8"

	"gitlab.com/koushamad/aviary/guest/linux/internal/clean"
	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// The command of a request for root (stage R, review B1 and S2). The sudo
// front sends the command as a list. The guest agent (root) resolves its
// first word to an absolute path it can trust, renders the whole list as one
// shell-quoted line (the text the person sees) and, for "Allow once", writes
// a sudoers rule for exactly that command line. A list the rule cannot
// express exactly is refused rather than widened.

// rootSearchPath is where a bare command name is looked up, in order. It is
// Ubuntu's secure_path of sudo, so the rule names the program sudo runs.
var rootSearchPath = []string{"/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin"}

// rootLinkHops bounds the symbolic links followed while a path is checked.
const rootLinkHops = 32

// rootCommand is a checked command of a request for root.
type rootCommand struct {
	argv  []string // argv[0] is absolute
	full  bool     // allowing it once gives full root (givesFullRoot)
	canon string   // the whole command, shell-quoted
	shown string   // canon as the person sees it: cut with a mark when too long
	cut   bool     // shown is not the whole command
	rule  string   // the sudoers line of a grant "once", with its line feed
}

// parseRootCommand checks argv and builds its rendering and its sudoers rule.
// owners are the uids that may own the program and every folder on its way;
// see rootOwners.
func parseRootCommand(argv []string, owners []uint32) (*rootCommand, error) {
	if len(argv) == 0 {
		return nil, errors.New("no command")
	}
	path, err := resolveRootProgram(argv[0], owners)
	if err != nil {
		return nil, err
	}
	switch filepath.Base(path) {
	case "sudo", "sudoedit":
		return nil, fmt.Errorf("%s cannot be allowed once", filepath.Base(path))
	}
	args := argv[1:]
	escaped := make([]string, 0, len(args))
	for i, a := range args {
		e, err := sudoersArg(a, i == 0)
		if err != nil {
			return nil, err
		}
		escaped = append(escaped, e)
	}
	full := append([]string{path}, args...)
	quoted := make([]string, len(full))
	for i, a := range full {
		quoted[i] = escapeNonASCII(shellQuote(a))
	}
	c := &rootCommand{argv: full, canon: strings.Join(quoted, " ")}
	c.shown = proto.CleanAccessReason(c.canon)
	c.cut = c.shown != c.canon
	// No argument in the rule means any argument; "" means none.
	tail := `""`
	if len(escaped) > 0 {
		tail = strings.Join(escaped, " ")
	}
	c.rule = clean.AgentUser + " ALL=(root) NOPASSWD: " + path + " " + tail + "\n"
	return c, nil
}

// rootOwners are the uids a program for root may be owned by: root, and the
// guest's own user when it does not run as root (tests).
func rootOwners() []uint32 {
	owners := []uint32{0}
	if uid := os.Geteuid(); uid != 0 {
		owners = append(owners, uint32(uid))
	}
	return owners
}

// resolveRootProgram returns the absolute path of name. A bare name is looked
// up in rootSearchPath; the first match is taken, as sudo does. A path with a
// slash must be absolute and clean. The program and every folder and link on
// its way must be owned by one of owners and writable by no one else, so the
// agent's user cannot change what the rule names.
func resolveRootProgram(name string, owners []uint32) (string, error) {
	if !safePath(name) {
		return "", fmt.Errorf("the command name %q holds characters a sudoers rule cannot name", name)
	}
	path := name
	switch {
	case filepath.IsAbs(name):
		if filepath.Clean(name) != name {
			return "", fmt.Errorf("the path %q is not clean", name)
		}
	case strings.Contains(name, "/"):
		return "", fmt.Errorf("the path %q is relative", name)
	default:
		path = ""
		for _, dir := range rootSearchPath {
			p := filepath.Join(dir, name)
			if info, err := os.Stat(p); err == nil && info.Mode().IsRegular() && info.Mode().Perm()&0o111 != 0 {
				path = p
				break
			}
		}
		if path == "" {
			return "", fmt.Errorf("%s: command not found", name)
		}
	}
	if err := checkTrustedPath(path, owners); err != nil {
		return "", err
	}
	return path, nil
}

// safePath reports whether s holds only characters a sudoers command path may
// hold without escaping.
func safePath(s string) bool {
	if s == "" || s == "." || s == ".." {
		return false
	}
	for _, r := range s {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || strings.ContainsRune("._+@/-", r)) {
			return false
		}
	}
	return true
}

// checkTrustedPath walks path from the root folder. Every folder on the way
// and the folder of every link must be trusted (owned by one of owners, not
// group or world writable); a link is followed and the walk starts again on
// its target. The last part must be a trusted regular file with an execute
// bit.
func checkTrustedPath(path string, owners []uint32) error {
	trusted := func(p string, info os.FileInfo) error {
		st, ok := info.Sys().(*syscall.Stat_t)
		if !ok {
			return fmt.Errorf("%s: no owner", p)
		}
		owned := false
		for _, o := range owners {
			owned = owned || st.Uid == o
		}
		if !owned {
			return fmt.Errorf("%s is not owned by root", p)
		}
		if info.Mode().Perm()&0o022 != 0 {
			return fmt.Errorf("%s may be written by others", p)
		}
		return nil
	}
	for hops := 0; hops <= rootLinkHops; hops++ {
		info, err := os.Lstat("/")
		if err != nil {
			return err
		}
		if err := trusted("/", info); err != nil {
			return err
		}
		parts := strings.Split(strings.TrimPrefix(path, "/"), "/")
		cur := "/"
		next := ""
		for i, part := range parts {
			p := filepath.Join(cur, part)
			info, err := os.Lstat(p)
			if err != nil {
				return err
			}
			if info.Mode()&os.ModeSymlink != 0 {
				target, err := os.Readlink(p)
				if err != nil {
					return err
				}
				if !filepath.IsAbs(target) {
					target = filepath.Join(cur, target)
				}
				next = filepath.Join(append([]string{target}, parts[i+1:]...)...)
				break
			}
			if err := trusted(p, info); err != nil {
				return err
			}
			last := i == len(parts)-1
			if !last && !info.IsDir() {
				return fmt.Errorf("%s is not a folder", p)
			}
			if last && (!info.Mode().IsRegular() || info.Mode().Perm()&0o111 == 0) {
				return fmt.Errorf("%s is not a program", p)
			}
			cur = p
		}
		if next == "" {
			return nil
		}
		path = next
	}
	return fmt.Errorf("more than %d links", rootLinkHops)
}

// sudoersArg escapes one argument for a sudoers rule, or refuses it. sudo
// joins the arguments with spaces and compares the text, and glob
// characters, backslashes and quotes change how it compares, so an argument
// with any of them, with a space, an empty one or a character that is not
// printable cannot be named exactly and is refused. ',', ':', '=' and '#'
// are escaped with a backslash. A first argument that starts with '^' would
// make the arguments a regular expression and is refused too.
func sudoersArg(a string, first bool) (string, error) {
	if a == "" {
		return "", errors.New("an empty argument cannot be allowed once")
	}
	if !utf8.ValidString(a) {
		return "", errors.New("an argument is not valid UTF-8")
	}
	if first && strings.HasPrefix(a, "^") {
		return "", errors.New("a first argument that starts with ^ cannot be allowed once")
	}
	var b strings.Builder
	for _, r := range a {
		switch {
		case unicode.IsSpace(r) || !unicode.IsGraphic(r) || strings.ContainsRune("\\*?[]\"", r):
			return "", fmt.Errorf("the argument %q holds %q, which a sudoers rule cannot name exactly", a, r)
		case strings.ContainsRune(",:=#", r):
			b.WriteByte('\\')
		}
		b.WriteRune(r)
	}
	return b.String(), nil
}

// shellQuote renders one word as sh reads it: bare when it holds only safe
// characters, else in single quotes.
func shellQuote(s string) string {
	safe := s != ""
	for _, r := range s {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || strings.ContainsRune("_@%+=:,./-", r)) {
			safe = false
			break
		}
	}
	if safe {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// fullRootPrograms run code they read from a file, a word or a prompt: a
// shell, an interpreter, a build tool, a package tool that runs local
// scripts, a program that runs another program, an editor or pager with a
// shell escape. Allowing one of them once gives the agent full root (stage R
// re-review, R-S1). Names ending in a version ("python3.12", "perl5.36") are
// matched by their stem in fullRootStems.
var fullRootPrograms = map[string]bool{
	"sh": true, "bash": true, "dash": true, "zsh": true, "ksh": true, "mksh": true, "fish": true,
	"csh": true, "tcsh": true, "busybox": true, "node": true, "nodejs": true, "deno": true, "bun": true,
	"tclsh": true, "wish": true, "awk": true, "gawk": true, "mawk": true, "nawk": true,
	"make": true, "gmake": true, "cmake": true, "ninja": true, "env": true, "xargs": true,
	"nice": true, "nohup": true, "timeout": true, "stdbuf": true, "setsid": true, "flock": true,
	"chroot": true, "strace": true, "ltrace": true, "gdb": true, "script": true, "watch": true,
	"su": true, "runuser": true, "systemd-run": true, "nsenter": true, "unshare": true,
	"pip": true, "npm": true, "npx": true, "yarn": true, "pnpm": true, "cargo": true, "go": true,
	"gem": true, "bundle": true, "composer": true, "git": true,
	"vi": true, "vim": true, "nvim": true, "nano": true, "emacs": true, "less": true, "more": true,
	"man": true,
}

// fullRootStems match a program name with a version after the stem.
var fullRootStems = []string{"python", "perl", "ruby", "php", "lua", "pip", "node"}

// fullRootFindActions make find run a program or change files.
var fullRootFindActions = map[string]bool{"-exec": true, "-execdir": true, "-ok": true, "-okdir": true, "-delete": true, "-fprint": true, "-fprintf": true, "-fls": true}

// givesFullRoot reports whether allowing argv once gives the agent's user
// (uid, gid) full root: its program is in fullRootPrograms, it is find with an
// action that runs or writes, or a word names a path the agent can change.
// Spec is silent: a relative path ("./x", "a/b") counts as changeable, since
// sudo runs in the caller's folder, which the guest does not know; a bare
// word without a slash is not judged as a path.
func givesFullRoot(argv []string, uid, gid uint32) bool {
	if len(argv) == 0 {
		return false
	}
	name := filepath.Base(argv[0])
	if fullRootPrograms[name] {
		return true
	}
	for _, stem := range fullRootStems {
		if rest, ok := strings.CutPrefix(name, stem); ok && strings.Trim(rest, "0123456789.") == "" {
			return true
		}
	}
	for _, a := range argv[1:] {
		if name == "find" && fullRootFindActions[a] {
			return true
		}
		words := []string{a}
		if _, value, ok := strings.Cut(a, "="); ok {
			words = append(words, value)
		}
		if i := strings.IndexByte(a, '/'); i > 0 && strings.HasPrefix(a, "-") {
			words = append(words, a[i:]) // -f/tmp/x
		}
		for _, w := range words {
			if agentCanChange(w, uid, gid) {
				return true
			}
		}
	}
	return false
}

// agentCanChange reports whether word is a path the agent's user (uid, gid)
// can change: a relative path with a slash, or an absolute path where the
// file, or any folder on its way, is the agent's or writable by it. A path
// that does not exist counts when the agent may create it. Every path is
// read with Stat, so links are followed as the program would follow them.
func agentCanChange(word string, uid, gid uint32) bool {
	if !strings.Contains(word, "/") {
		return false
	}
	if !strings.HasPrefix(word, "/") {
		return true
	}
	writable := func(info os.FileInfo) bool {
		st, ok := info.Sys().(*syscall.Stat_t)
		if !ok {
			return true
		}
		perm := info.Mode().Perm()
		return st.Uid == uid || perm&0o002 != 0 || perm&0o020 != 0 && (st.Gid == gid || st.Gid != 0)
	}
	parts := strings.Split(strings.Trim(filepath.Clean(word), "/"), "/")
	cur := "/"
	parentSticky := false
	parentWritable := false
	for _, part := range parts {
		if part == "" {
			break
		}
		cur = filepath.Join(cur, part)
		info, err := os.Stat(cur)
		if err != nil {
			// The agent may create it when it may write the folder.
			return parentWritable
		}
		if parentWritable && !parentSticky {
			// It may rename or replace anything in that folder.
			return true
		}
		if parentWritable && parentSticky {
			if st, ok := info.Sys().(*syscall.Stat_t); !ok || st.Uid == uid {
				return true
			}
		}
		if writable(info) && !info.IsDir() {
			return true
		}
		parentWritable = info.IsDir() && writable(info)
		parentSticky = info.Mode()&os.ModeSticky != 0
	}
	return parentWritable && !parentSticky
}

// escapeNonASCII shows every rune outside printable ASCII as \u{XXXX} (re-review
// R-N2), so a combining mark or a look-alike letter cannot hide in the text the
// person sees. The text stays unambiguous: an argument with a backslash is
// refused (sudoersArg) and a program path is ASCII only (safePath).
func escapeNonASCII(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r > 0x7E {
			fmt.Fprintf(&b, "\\u{%X}", r)
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}
