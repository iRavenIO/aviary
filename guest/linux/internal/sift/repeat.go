package sift

// The repeat: a command that prints the same large output again in the same
// folder is answered with one line that names the stored copy.
//
// Only what this agent itself was given counts: the memory is one file in the store's folder for
// each session and agent, so a subagent never gets the line for what the main agent saw. The plan
// says nothing about a context compaction, after which the agent may no longer have the first
// answer, and the hook cannot see one. So the line is bounded: it is given once after a full
// answer (the next run shows the output again), only within the next RepeatCalls tool calls and
// RepeatAge. Every run of the command forgets what was remembered for it, so the line never
// speaks of a run older than one that printed something else or could not be compared.

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

const (
	// RepeatBytes is the size an output must be over to be answered as a repeat.
	RepeatBytes = 4 << 10
	// RepeatCalls is how many tool calls after the full answer the repeat line is still given,
	// and RepeatAge how long.
	RepeatCalls = 5
	RepeatAge   = 10 * time.Minute
	// seenPrefix starts the name of a memory file. It holds a dot, which no id does.
	seenPrefix = ".seen-"
	seenAge    = 24 * time.Hour
	seenBytes  = 64 << 10
)

// Call names one tool call of one agent. Command is empty for a tool that is not Bash.
type Call struct {
	Session, Agent, Dir, Command string
}

// RepeatLine is the answer for a repeated output, ago tool calls after the run it names.
func RepeatLine(id string, ago int) string {
	calls := " tool calls ago"
	if ago == 1 {
		calls = " tool call ago"
	}
	return "[Aviary: same output as an earlier successful run of this command, " + strconv.Itoa(ago) +
		calls + ". aviary-sift recall " + id + "]"
}

type seenEntry struct {
	Hash string `json:"hash"`
	ID   string `json:"id"`
	At   int    `json:"at"`
	When int64  `json:"when"`
}

type memory struct {
	Calls int                  `json:"calls"`
	Seen  map[string]seenEntry `json:"seen"`
}

func digest(a, b string) string {
	h := sha256.New()
	_, _ = io.WriteString(h, a)
	_, _ = h.Write([]byte{0})
	_, _ = io.WriteString(h, b)
	return hex.EncodeToString(h.Sum(nil))
}

// key names a command in a folder, switched off or not.
func (c Call) key() string {
	return digest(c.Dir, strings.TrimSpace(strings.ReplaceAll(c.Command, "AVIARY_SIFT=0 ", "")))
}

// Earlier is what the agent was given for a command, Ago tool calls ago.
type Earlier struct {
	ID   string
	Ago  int
	hash string
}

// Same tells whether these are the earlier texts and the store still has them.
func (e Earlier) Same(s *Store, stdout, stderr string) bool {
	full := stdout
	if stderr != "" {
		if full != "" && full[len(full)-1] != '\n' {
			full += "\n"
		}
		full += stderr
	}
	stored, err := s.Get(e.ID)
	return e.hash == digest(stdout, stderr) && err == nil && stored == full
}

// Tick counts one tool call, of any kind. It forgets what was remembered for the call's command
// and returns it. With nothing remembered for the agent it writes nothing.
func (s *Store) Tick(c Call) (Earlier, bool) {
	m := s.recollect(c)
	if len(m.Seen) == 0 {
		return Earlier{}, false
	}
	m.Calls++
	now := s.now()
	for key, e := range m.Seen {
		if m.Calls-e.At > RepeatCalls || now.Sub(time.Unix(0, e.When)) > RepeatAge {
			delete(m.Seen, key)
		}
	}
	var e seenEntry
	found := false
	if c.Command != "" {
		e, found = m.Seen[c.key()]
		delete(m.Seen, c.key())
	}
	// Without a saved memory the line could be given again and again.
	if !s.save(c, m) {
		return Earlier{}, false
	}
	return Earlier{e.ID, m.Calls - e.At, e.Hash}, found
}

// Remember records that the agent was given this output, stored under id.
func (s *Store) Remember(c Call, stdout, stderr, id string) {
	m := s.recollect(c)
	m.Seen[c.key()] = seenEntry{digest(stdout, stderr), id, m.Calls, s.now().UnixNano()}
	s.save(c, m)
}

func memoryName(c Call) string { return seenPrefix + digest(c.Session, c.Agent) }

// recollect reads the memory of the call's agent; any doubt gives an empty one.
func (s *Store) recollect(c Call) memory {
	var m memory
	if fd, err := s.openDir(false); err == nil {
		defer func() { _ = unix.Close(fd) }()
		mfd, err := unix.Openat(fd, memoryName(c), unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
		if err == nil {
			f := os.NewFile(uintptr(mfd), seenPrefix)
			defer func() { _ = f.Close() }()
			var st unix.Stat_t
			if unix.Fstat(mfd, &st) == nil && st.Mode&unix.S_IFMT == unix.S_IFREG && int(st.Uid) == os.Geteuid() {
				if data, err := io.ReadAll(io.LimitReader(f, seenBytes)); err == nil && json.Unmarshal(data, &m) != nil {
					m = memory{}
				}
			}
		}
	}
	if m.Seen == nil {
		m.Seen = map[string]seenEntry{}
	}
	return m
}

// save writes the memory through a temp file, so that a reader never sees half of it. Two hooks
// at once may lose one of their changes; that costs a repeat line, no output.
func (s *Store) save(c Call, m memory) bool {
	data, err := json.Marshal(m)
	if err != nil || len(data) > seenBytes {
		return false
	}
	fd, err := s.openDir(true)
	if err != nil {
		return false
	}
	defer func() { _ = unix.Close(fd) }()
	suffix, err := s.random(16)
	if err != nil {
		return false
	}
	tmp := tempPrefix + suffix
	tfd, err := unix.Openat(fd, tmp, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return false
	}
	f := os.NewFile(uintptr(tfd), tmp)
	_, werr := f.Write(data)
	if cerr := f.Close(); werr != nil || cerr != nil || unix.Renameat(fd, tmp, fd, memoryName(c)) != nil {
		_ = unix.Unlinkat(fd, tmp, 0)
		return false
	}
	return true
}
