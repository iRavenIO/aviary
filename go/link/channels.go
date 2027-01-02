package link

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"path"
	"slices"
	"strings"
	"time"
	"unicode/utf8"
)

// This file says what the guest program and the keeper of a run send each other over a link: the streams, and
// the messages on them. The text of it is the section "Channels" of SPEC.md.

// Side names one end of a link.
type Side uint8

const (
	KeeperSide Side = iota + 1
	GuestSide
)

func (s Side) String() string {
	switch s {
	case KeeperSide:
		return "keeper"
	case GuestSide:
		return "guest"
	}
	return "nobody"
}

// Channel is a use of a stream that both ends know.
type Channel struct {
	Name   string
	Lane   Lane
	Class  Class
	Opener Side
	// Sender is the one end that sends, or zero when both do.
	Sender Side
	// Many says that the label carries an id: "output/main". Otherwise the label is the name.
	Many bool
}

// The channels. There are no others: a stream that fits none of them ends the link.
var (
	// ControlChannel carries messages, both ways. The keeper opens it first, and once.
	ControlChannel = Channel{Name: "control", Lane: Main, Class: Control, Opener: KeeperSide}
	// InputChannel, OutputChannel and ErrorChannel carry the bytes of one exec, unchanged. The guest opens
	// them after a Start and before it says Started, so an id there is always one that the keeper gave.
	InputChannel  = Channel{Name: "input", Lane: Main, Class: Interactive, Opener: GuestSide, Sender: KeeperSide, Many: true}
	OutputChannel = Channel{Name: "output", Lane: Main, Class: Interactive, Opener: GuestSide, Sender: GuestSide, Many: true}
	ErrorChannel  = Channel{Name: "error", Lane: Main, Class: Interactive, Opener: GuestSide, Sender: GuestSide, Many: true}
	// FilesChannel carries one transfer of files, or one thing done with them. See files.go.
	FilesChannel = Channel{Name: "files", Lane: Main, Class: Bulk, Opener: KeeperSide, Many: true}
	// ReportsChannel carries what the guest saw, as messages.
	ReportsChannel = Channel{Name: "reports", Lane: Main, Class: Interactive, Opener: GuestSide, Sender: GuestSide}
	// SignChannel carries one question for a signature with the SSH key of the person, and its answer: one message of an SSH
	// agent each way, with its length before it (WriteSigned). The guest opens one only after a Configure that allowed it.
	SignChannel = Channel{Name: "sign", Lane: Main, Class: Interactive, Opener: GuestSide, Many: true}
	// TunnelChannel carries the packets of the program's network. See WritePacket.
	TunnelChannel = Channel{Name: "tunnel", Lane: Frames, Class: Interactive, Opener: GuestSide}
)

var channels = []Channel{
	ControlChannel, InputChannel, OutputChannel, ErrorChannel, FilesChannel, ReportsChannel, SignChannel, TunnelChannel,
}

// MainExec is the id of the run's own program. Every other id is an exec beside it.
const MainExec = "main"

// ResetNotOffered is the code with which an end gives up a stream of a known channel that it does not serve.
const ResetNotOffered = 1

// ErrChannel says that a stream or a message is none of those that both ends know. End the link then.
var ErrChannel = errors.New("link: the peer sent what no channel allows")

func refused(format string, a ...any) error {
	return fmt.Errorf("%w: "+format, append([]any{ErrChannel}, a...)...)
}

// ValidID says whether id may name an exec or a transfer.
func ValidID(id string) bool {
	if id == "" || len(id) > 64 {
		return false
	}
	return strings.IndexFunc(id, func(r rune) bool {
		return (r < 'a' || r > 'z') && (r < '0' || r > '9') && r != '-'
	}) < 0
}

// Side says which end l is.
func (l *Link) Side() Side {
	if l.guest {
		return GuestSide
	}
	return KeeperSide
}

// OpenChannel opens a stream of ch. id is empty unless ch.Many.
func (l *Link) OpenChannel(ctx context.Context, ch Channel, id string) (*Stream, error) {
	if ch.Opener != l.Side() {
		return nil, fmt.Errorf("link: the %s does not open the channel %s", l.Side(), ch.Name)
	}
	label := ch.Name
	if ch.Many {
		if !ValidID(id) {
			return nil, errors.New("link: a bad id for a channel")
		}
		label += "/" + id
	} else if id != "" {
		return nil, fmt.Errorf("link: the channel %s takes no id", ch.Name)
	}
	return l.Open(ctx, ch.Lane, ch.Class, label)
}

// Channel says which channel a stream is, and the id in its label. It checks the label, the lane, the class
// and which end opened it. An error is ErrChannel: the caller ends the link.
func (s *Stream) Channel() (Channel, string, error) {
	opener := s.link.Side()
	if !s.local {
		opener = KeeperSide + GuestSide - opener
	}
	lane := Frames
	if s.lane == s.link.lanes[Main] { // which stays the same for the whole link
		lane = Main
	}
	name, id, many := strings.Cut(s.label, "/")
	for _, ch := range channels {
		if ch.Name != name || ch.Many != many {
			continue
		}
		if ch.Lane != lane || ch.Class != s.class || ch.Opener != opener || many && !ValidID(id) {
			break
		}
		return ch, id, nil
	}
	return Channel{}, "", refused("a stream with the label %.80q", s.label)
}

// Refuse ends the link because the peer broke the rules of the channels. It tells the peer so, and waits like
// Close.
func (l *Link) Refuse() error {
	l.mu.Lock()
	l.end(ErrChannel, EndFault, true)
	l.mu.Unlock()
	l.wg.Wait()
	return nil
}

// Ended says whether nothing more will come from s: the peer ended or reset it, its connection broke, or this
// end closed it. A Stream of Frames can end before Accept gives it.
func (s *Stream) Ended() bool {
	s.link.mu.Lock()
	defer s.link.mu.Unlock()
	return s.closed || s.err != nil || s.finGot && len(s.in) == 0
}

// Message is one message of ControlChannel or ReportsChannel.
type Message interface {
	kind() kind
	check() error
}

type kind uint8

// The kinds. From 0x40 on they come from the guest.
const (
	kindConfigure  kind = 0x01
	kindStart      kind = 0x02
	kindSignal     kind = 0x03
	kindResize     kind = 0x04
	kindStop       kind = 0x05
	kindHalt       kind = 0x06
	kindHello      kind = 0x41
	kindConfigured kind = 0x42
	kindStarted    kind = 0x43
	kindNotStarted kind = 0x44
	kindExited     kind = 0x45
	kindStopped    kind = 0x46
	kindDrops      kind = 0x61 // on ReportsChannel only
	kindMode       kind = 0x62 // on ReportsChannel only

	// These and those from 0x80 on, which both ends send, are on FilesChannel only.
	kindPut     kind = 0x21
	kindGet     kind = 0x22
	kindClone   kind = 0x23
	kindBase    kind = 0x24
	kindResult  kind = 0x25
	kindLive    kind = 0x26
	kindDone    kind = 0x71
	kindCloned  kind = 0x72
	kindFailed  kind = 0x73
	kindEntries kind = 0x81
	kindData    kind = 0x82
	kindEnd     kind = 0x83
)

// MaxMessage is the length of the longest message with its kind. A guest sends at most MaxGuestMessage.
const (
	MaxMessage      = 1 << 20
	MaxGuestMessage = 16 << 10
	MaxFilesMessage = 256 << 10 // on FilesChannel, from either end
)

// maxText is the length of a text that explains an error.
const maxText = 1024

// ContractVersion is the version of this file that Hello names. A keeper ends a run whose guest names another.
const ContractVersion = 1

// Hello is the first message of the guest on each new link.
type Hello struct {
	Contract int `json:"contract"`
	// Version is that of the guest program.
	Version string `json:"version"`
	// Ended is true when this guest already lost a keeper. Its program is over and it starts nothing more.
	Ended bool `json:"ended"`
	// Kernel is the release of the kernel that the guest runs on, and BootID that of the same kernel. They are the
	// guest's word (ThisKernel); the keeper holds them against what the cluster says of its nodes.
	Kernel string `json:"kernel,omitempty"`
	BootID string `json:"boot_id,omitempty"`
}

// Configure is the first message of the keeper, once in the life of a guest that is not Ended.
type Configure struct {
	// MAC is the address of the program's network device, as av-netstack was told: 02:xx:xx:xx:xx:xx.
	MAC string `json:"mac"`
	// CertificateAuthority is the certificate of the run's own authority, in PEM. Empty for none.
	CertificateAuthority string `json:"certificate_authority"`
	// Probes are addresses (ip:port) that the pod must not reach. The guest tries each before anything of
	// the program exists, and before its own filter could hide a hole in the cluster's rule.
	Probes []string `json:"probes"`
	// Canary is the address (ip:port) of the keeper's canary, or empty. The guest tries Probes only after Settle found
	// it closed. A guest that does not know the member refuses the message, so it starts nothing.
	Canary string `json:"canary,omitempty"`
	// ResumeSeconds is how long the program may go on without its keeper when the link breaks. 0 is DefaultResume; at
	// most MaxResume.
	ResumeSeconds int `json:"resume_seconds"`
	// Sign says that programs may ask for a signature with the SSH key of the person. A guest that does not know the member
	// refuses the message.
	Sign bool `json:"sign,omitempty"`
}

// The time that a program goes on without its keeper.
const (
	DefaultResume = 20 * time.Second
	MaxResume     = 10 * time.Minute
)

// Configured says that the network of the program stands. Nothing was started before it.
type Configured struct {
	// Reached are those of Configure.Probes that accepted a connection. That is no error of the guest: the keeper
	// decides, and starts nothing unless each one is on the machine's own node.
	Reached []string `json:"reached"`
	// Error is why the machine is not ready, or empty. The guest starts nothing then.
	Error string `json:"error"`
	// RuleLate says beside Error that the canary was still open when the time was over, so no probe was tried. A guest
	// sends it only to a keeper that named a canary.
	RuleLate bool `json:"rule_late,omitempty"`
}

// Size is that of a terminal.
type Size struct {
	Columns uint16 `json:"columns"`
	Rows    uint16 `json:"rows"`
}

// Start starts a program: the run's own with the id MainExec, or an exec beside it.
type Start struct {
	ID string `json:"id"`
	// Argv is the program and its arguments. No shell reads them.
	Argv []string `json:"argv"`
	// Dir is the working folder, absolute.
	Dir string `json:"dir"`
	// Env is the whole environment, each NAME=value. It can hold secrets: never log it.
	Env []string `json:"env"`
	// Input says whether the program gets an open input. InputChannel is opened only then.
	Input bool `json:"input"`
	// Terminal gives the program a terminal of this size. ErrorChannel is not opened then, and Input is true.
	Terminal *Size `json:"terminal"`
	// Root starts the program as root, with what a package manager needs and nothing of the guest's own. The keeper
	// sets it only for the run's own program, in a machine that is a VM of its own.
	Root bool `json:"root,omitempty"`
	// Form says what the guest must know of an agent, as JSON text: the files of its home. The guest writes them before the
	// program starts, with no other rights than the program has. Empty for a command and for an exec.
	Form string `json:"form,omitempty"`
	// Files belong to root and lie below /etc. The guest writes them before the program starts, and the program can read
	// and not change them. Only with a Form.
	Files []RootFile `json:"files,omitempty"`
}

// RootFile is one file of root that everybody can read.
type RootFile struct {
	Path string `json:"path"`
	Text string `json:"text"`
}

// MaxForm is the most bytes of a Form. MaxRootFiles and MaxRootBytes are the most files of a Start and their bytes.
const (
	MaxForm      = 4 << 10
	MaxRootFiles = 16
	MaxRootBytes = 32 << 10
)

// Started says that the program of a Start runs. Its streams are open.
type Started struct {
	ID string `json:"id"`
}

// NotStarted says that a Start failed. There is no Exited for it.
type NotStarted struct {
	ID    string `json:"id"`
	Error string `json:"error"`
}

// Signal sends a signal to a program and its process group. One that is over is no error.
type Signal struct {
	ID     string `json:"id"`
	Signal string `json:"signal"` // one of Signals
}

// Signals are the names that Signal knows.
var Signals = []string{"SIGHUP", "SIGINT", "SIGQUIT", "SIGTERM", "SIGKILL", "SIGUSR1", "SIGUSR2"}

// Halt makes every process of the run stand still, or go on. None ends, and what starts meanwhile waits. The requests about
// files are answered as before.
type Halt struct {
	On bool `json:"on"`
}

// Resize gives the terminal of a program another size.
type Resize struct {
	ID   string `json:"id"`
	Size Size   `json:"size"`
}

// Exited says how a program ended. Its output may still be on its way: it is complete when OutputChannel and
// ErrorChannel gave their end.
type Exited struct {
	ID string `json:"id"`
	// Status is the exit status, 0 when Signal is not 0.
	Status int `json:"status"`
	// Signal is the number of the signal that ended the program, or 0.
	Signal int `json:"signal"`
}

// Stop ends every program of the run: SIGTERM, then after the grace SIGKILL to all that is left. Nothing
// starts after it. The network stops with the last program.
type Stop struct {
	GraceSeconds int `json:"grace_seconds"` // 0 to 600
}

// Stopped answers Stop when no process of the program is left. Files can still be moved.
type Stopped struct{}

// Mode is on ReportsChannel: the permission mode that the agent is in, as its own hook said. It is a claim of the program.
type Mode struct {
	Mode string `json:"mode"`
}

// Modes are the values of a Mode.
var Modes = []string{"default", "acceptEdits", "plan", "bypassPermissions"}

// Drops is on ReportsChannel: how many packets tried to leave past the tunnel since the start.
type Drops struct {
	Packets uint64 `json:"packets"`
}

func (Hello) kind() kind      { return kindHello }
func (Configure) kind() kind  { return kindConfigure }
func (Configured) kind() kind { return kindConfigured }
func (Start) kind() kind      { return kindStart }
func (Started) kind() kind    { return kindStarted }
func (NotStarted) kind() kind { return kindNotStarted }
func (Signal) kind() kind     { return kindSignal }
func (Resize) kind() kind     { return kindResize }
func (Halt) kind() kind       { return kindHalt }
func (Exited) kind() kind     { return kindExited }
func (Stop) kind() kind       { return kindStop }
func (Stopped) kind() kind    { return kindStopped }
func (Drops) kind() kind      { return kindDrops }
func (Mode) kind() kind       { return kindMode }

func must(ok bool, what string) error {
	if !ok {
		return refused("%s", what)
	}
	return nil
}

func (m Hello) check() error {
	return must(m.Contract > 0 && len(m.Version) <= 64 && len(m.Kernel) <= 128 && len(m.BootID) <= 64, "hello")
}

func (m Configure) check() error {
	mac, err := net.ParseMAC(m.MAC)
	// One device, of its own: not a group, and named by nobody.
	if err != nil || len(mac) != 6 || mac[0]&3 != 2 {
		return refused("the address of the network device")
	}
	if err := addresses(m.Probes); err != nil {
		return err
	}
	if m.Canary != "" {
		if err := addresses([]string{m.Canary}); err != nil {
			return err
		}
	}
	if m.ResumeSeconds < 0 || m.ResumeSeconds > int(MaxResume/time.Second) {
		return refused("the time without a keeper")
	}
	return must(len(m.CertificateAuthority) <= 64<<10, "the certificate")
}

func (m Configured) check() error {
	if len(m.Error) > maxText {
		return refused("configured")
	}
	return addresses(m.Reached)
}

func addresses(all []string) error {
	if len(all) > 32 {
		return refused("too many probes")
	}
	for _, a := range all {
		if p, err := netip.ParseAddrPort(a); err != nil || p.Addr().Zone() != "" {
			return refused("the address of a probe")
		}
	}
	return nil
}

func (s Size) valid() bool {
	return s.Columns >= 1 && s.Columns <= 1000 && s.Rows >= 1 && s.Rows <= 1000
}

func (m Start) check() error {
	// Text that is not UTF-8 would arrive as other text.
	bad := func(s string) bool { return strings.ContainsRune(s, 0) || !utf8.ValidString(s) }
	switch {
	case !ValidID(m.ID):
		return refused("the id of a start")
	case len(m.Argv) == 0 || len(m.Argv) > 4096 || m.Argv[0] == "" || slices.ContainsFunc(m.Argv, bad):
		return refused("the arguments")
	case !validFolder(m.Dir):
		return refused("the working folder")
	case len(m.Env) > 4096:
		return refused("the environment")
	case m.Terminal != nil && (!m.Terminal.valid() || !m.Input):
		return refused("the terminal")
	case m.Form != "" && (m.ID != MainExec || m.Root || len(m.Form) > MaxForm || bad(m.Form)):
		return refused("the form of an agent")
	case len(m.Files) > MaxRootFiles || len(m.Files) > 0 && m.Form == "":
		return refused("the files of root")
	}
	paths, bytes := map[string]struct{}{}, 0
	for _, f := range m.Files {
		_, twice := paths[f.Path]
		bytes += len(f.Text)
		if twice || bad(f.Path) || bad(f.Text) || !strings.HasPrefix(f.Path, "/etc/") || path.Clean(f.Path) != f.Path || len(f.Path) > 256 || bytes > MaxRootBytes {
			return refused("the files of root")
		}
		paths[f.Path] = struct{}{}
	}
	names := make(map[string]struct{}, len(m.Env))
	for _, e := range m.Env {
		name, _, ok := strings.Cut(e, "=")
		if _, twice := names[name]; !ok || name == "" || twice || bad(e) {
			return refused("the environment") // without its text: it can hold a secret
		}
		names[name] = struct{}{}
	}
	return nil
}

func (m Started) check() error { return must(ValidID(m.ID), "the id of started") }

func (m NotStarted) check() error {
	return must(ValidID(m.ID) && len(m.Error) <= maxText, "not started")
}

func (m Signal) check() error {
	return must(ValidID(m.ID) && slices.Contains(Signals, m.Signal), "signal")
}

func (Halt) check() error     { return nil }
func (m Resize) check() error { return must(ValidID(m.ID) && m.Size.valid(), "resize") }

func (m Exited) check() error {
	return must(ValidID(m.ID) && m.Status >= 0 && m.Status <= 255 && m.Signal >= 0 && m.Signal <= 64 &&
		(m.Signal == 0 || m.Status == 0), "exited")
}

func (m Stop) check() error {
	return must(m.GraceSeconds >= 0 && m.GraceSeconds <= 600, "the grace of a stop")
}
func (Stopped) check() error { return nil }
func (Drops) check() error   { return nil }
func (m Mode) check() error  { return must(slices.Contains(Modes, m.Mode), "the permission mode") }

// sender says which end sends messages of a kind, zero for both, and on which channel.
func (k kind) sender() (Side, string) {
	switch {
	case k >= 0x80:
		return 0, FilesChannel.Name
	case k >= 0x70:
		return GuestSide, FilesChannel.Name
	case k >= 0x20 && k < 0x40:
		return KeeperSide, FilesChannel.Name
	case k == kindDrops || k == kindMode:
		return GuestSide, ReportsChannel.Name
	case k >= 0x40:
		return GuestSide, ControlChannel.Name
	}
	return KeeperSide, ControlChannel.Name
}

func (k kind) limit() int {
	side, name := k.sender()
	switch {
	case name == FilesChannel.Name:
		return MaxFilesMessage
	case side == GuestSide:
		return MaxGuestMessage
	}
	return MaxMessage
}

// WriteMessage sends one message in one Write. It refuses what the peer would refuse. Callers that share w
// take turns.
func WriteMessage(w io.Writer, m Message) error {
	if err := m.check(); err != nil {
		return err
	}
	var body []byte
	if d, ok := m.(Data); ok {
		body = d.Bytes
	} else {
		var err error
		if body, err = json.Marshal(m); err != nil {
			return err
		}
	}
	if len(body)+1 > m.kind().limit() {
		return errors.New("link: the message is too long")
	}
	b := binary.BigEndian.AppendUint32(make([]byte, 0, 5+len(body)), uint32(len(body)+1))
	b = append(append(b, byte(m.kind())), body...)
	_, err := w.Write(b)
	return err
}

// ReadMessage reads one message that the end from sent on ch. The answer is a value, for example Start.
// io.EOF says that the peer ended the stream between two messages. An error that is ErrChannel says that
// the peer broke this protocol: the caller ends the link.
func ReadMessage(r io.Reader, ch Channel, from Side) (Message, error) {
	var head [5]byte
	if _, err := io.ReadFull(r, head[:4]); err != nil {
		if errors.Is(err, io.ErrUnexpectedEOF) {
			return nil, refused("a message that is cut off")
		}
		return nil, err
	}
	n := binary.BigEndian.Uint32(head[:4])
	if n < 2 || n > MaxMessage {
		return nil, refused("a message of %d bytes", n)
	}
	if _, err := io.ReadFull(r, head[4:]); err != nil {
		return nil, cutOff(err)
	}
	k := kind(head[4])
	if side, name := k.sender(); side != 0 && side != from || name != ch.Name {
		return nil, refused("the kind %#x from the %s on %s", head[4], from, ch.Name)
	}
	if int64(n) > int64(k.limit()) {
		return nil, refused("a message of %d bytes", n)
	}
	// It grows with what arrives, so a length alone takes no memory.
	var body bytes.Buffer
	if _, err := io.CopyN(&body, r, int64(n)-1); err != nil {
		return nil, cutOff(err)
	}
	return decodeMessage(k, body.Bytes())
}

func cutOff(err error) error {
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
		return refused("a message that is cut off")
	}
	return err
}

func decodeMessage(k kind, b []byte) (Message, error) {
	switch k {
	case kindHello:
		return strictly[Hello](b)
	case kindConfigure:
		return strictly[Configure](b)
	case kindConfigured:
		return strictly[Configured](b)
	case kindStart:
		return strictly[Start](b)
	case kindStarted:
		return strictly[Started](b)
	case kindNotStarted:
		return strictly[NotStarted](b)
	case kindSignal:
		return strictly[Signal](b)
	case kindResize:
		return strictly[Resize](b)
	case kindHalt:
		return strictly[Halt](b)
	case kindExited:
		return strictly[Exited](b)
	case kindStop:
		return strictly[Stop](b)
	case kindStopped:
		return strictly[Stopped](b)
	case kindDrops:
		return strictly[Drops](b)
	case kindMode:
		return strictly[Mode](b)
	case kindPut:
		return strictly[Put](b)
	case kindGet:
		return strictly[Get](b)
	case kindClone:
		return strictly[Clone](b)
	case kindBase:
		return strictly[Base](b)
	case kindResult:
		return strictly[Result](b)
	case kindLive:
		return strictly[Live](b)
	case kindDone:
		return strictly[Done](b)
	case kindCloned:
		return strictly[Cloned](b)
	case kindFailed:
		return strictly[Failed](b)
	case kindEntries:
		return strictly[Entries](b)
	case kindData:
		return Data{b}, nil
	case kindEnd:
		return strictly[End](b)
	}
	return nil, refused("the kind %#x", uint8(k))
}

// strictly reads b as exactly one T. It refuses what two readers could read in two ways: a member that T does
// not have, a member that comes twice, a name in other letters, bytes that are not UTF-8, and anything after
// the end. It gives no text of b in an error, since a Start can hold secrets.
func strictly[T Message](b []byte) (Message, error) {
	var m T
	if !utf8.Valid(b) || !plainNames(b) {
		return nil, refused("a message that is not strict JSON")
	}
	d := json.NewDecoder(bytes.NewReader(b))
	d.DisallowUnknownFields()
	if d.Decode(&m) != nil {
		return nil, refused("a message with other members than its kind has")
	}
	if _, err := d.Token(); !errors.Is(err, io.EOF) {
		return nil, refused("something after a message")
	}
	if err := m.check(); err != nil {
		return nil, err
	}
	return m, nil
}

// plainNames says whether b is an object in which no object has a name twice, and each name is of a to z and
// "_". encoding/json takes a name in any letters and the last of two that are the same.
func plainNames(b []byte) bool {
	type level struct {
		names map[string]struct{} // nil in an array
		value bool                // the next token is the value of a name
	}
	d := json.NewDecoder(bytes.NewReader(b))
	var open []level
	for first := true; first || len(open) > 0; first = false {
		t, err := d.Token()
		if err != nil {
			return false
		}
		if first && t != json.Delim('{') {
			return false
		}
		if t == json.Delim('}') || t == json.Delim(']') {
			open = open[:len(open)-1]
			continue
		}
		if len(open) > 0 {
			if top := &open[len(open)-1]; top.names != nil {
				if !top.value {
					name, _ := t.(string)
					_, twice := top.names[name]
					if twice || name == "" || strings.Trim(name, "abcdefghijklmnopqrstuvwxyz_") != "" {
						return false
					}
					top.names[name] = struct{}{}
					top.value = true
					continue
				}
				top.value = false
			}
		}
		switch t {
		case json.Delim('{'):
			open = append(open, level{names: map[string]struct{}{}})
		case json.Delim('['):
			open = append(open, level{})
		}
		if len(open) > 4 {
			return false
		}
	}
	return true
}

// A packet on TunnelChannel is one Ethernet frame with a length of 2 bytes before it.
const (
	MinPacket = 14        // the head of an Ethernet frame
	MaxPacket = 14 + 1500 // with the MTU of the program's network device
)

// WritePacket sends one Ethernet frame in one Write.
func WritePacket(w io.Writer, frame []byte) error {
	if len(frame) < MinPacket || len(frame) > MaxPacket {
		return errors.New("link: a packet of a wrong length")
	}
	b := binary.BigEndian.AppendUint16(make([]byte, 0, 2+len(frame)), uint16(len(frame)))
	_, err := w.Write(append(b, frame...))
	return err
}

// ReadPacket reads one Ethernet frame into buf, which has room for MaxPacket bytes. A length out of bounds and
// a frame that is cut off are ErrChannel. io.EOF says that the peer ended the stream between two frames.
func ReadPacket(r io.Reader, buf []byte) ([]byte, error) {
	var head [2]byte
	if _, err := io.ReadFull(r, head[:]); err != nil {
		if errors.Is(err, io.ErrUnexpectedEOF) {
			return nil, refused("a packet that is cut off")
		}
		return nil, err
	}
	n := int(binary.BigEndian.Uint16(head[:]))
	if n < MinPacket || n > MaxPacket {
		return nil, refused("a packet of %d bytes", n)
	}
	if _, err := io.ReadFull(r, buf[:n]); err != nil {
		return nil, cutOff(err)
	}
	return buf[:n], nil
}
