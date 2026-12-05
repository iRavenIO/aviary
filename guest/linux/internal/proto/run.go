package proto

import (
	"encoding/base64"
	"fmt"
	"path"
	"slices"
	"strings"
)

// The control messages of run VMs (M2, spec 14.3, 14.5; plan section 3).
//
// configureRun, startAgent and signal go from the host to the guest;
// agentExited goes from the guest to the host. They follow the rules of the
// other control messages: one JSON object, every field required, nothing
// unknown. The Swift side is ControlMessage.swift; the fixtures bind both.

// FilesystemModeIsolated is the only filesystem mode of v1 (plan ruling R2).
const FilesystemModeIsolated = "isolated"

// ShareTagValue is the value shareTag must have.
const ShareTagValue = "share"

// WorkspaceSubpathValue is the value workspaceSubpath must have.
const WorkspaceSubpathValue = "workspace"

// The two kinds of a standard stream of the agent (spec 14.3, B1).
const (
	AgentStreamTTY  = "tty"
	AgentStreamPipe = "pipe"
)

// The signals the host may send by name.
const (
	SignalNameTERM = "TERM"
	SignalNameINT  = "INT"
	SignalNameHUP  = "HUP"
	SignalNameQUIT = "QUIT"
	SignalNameKILL = "KILL"
)

// The Linux numbers of those signals.
const (
	SIGHUP  = 1
	SIGINT  = 2
	SIGQUIT = 3
	SIGKILL = 9
	SIGTERM = 15
)

// SignalNumber returns the Linux number of a signal name, and false for a name
// the protocol does not know.
func SignalNumber(name string) (int, bool) {
	switch name {
	case SignalNameHUP:
		return SIGHUP, true
	case SignalNameINT:
		return SIGINT, true
	case SignalNameQUIT:
		return SIGQUIT, true
	case SignalNameKILL:
		return SIGKILL, true
	case SignalNameTERM:
		return SIGTERM, true
	}
	return 0, false
}

// GuestUser is the user the agent runs as in the guest.
type GuestUser struct {
	Name string
	UID  int64
	GID  int64
	Home string
}

// HomeFile is one file the guest writes into the agent user's home before the
// agent starts.
type HomeFile struct {
	// Path is relative to the home folder, clean, with no "..".
	Path string
	// Mode is four octal digits; the first is 0.
	Mode string
	// Data is the content. On the wire it is canonical base64.
	Data []byte
}

// ConfigureRun is the first message to a run VM.
type ConfigureRun struct {
	RunID            string
	FilesystemMode   string
	ShareTag         string
	MountPath        string
	WorkspaceSubpath string
	GuestUser        GuestUser
	// WorkingFolder is the mount path or below it.
	WorkingFolder string
	Environment   map[string]string
	// Argv is the program and its arguments; at least one entry.
	Argv []string
	// CACertificate is PEM text. Empty until M3.
	CACertificate string
	// VMLocalFolders are paths relative to MountPath, bound to empty folders
	// on the VM's own disk.
	VMLocalFolders []string
	HomeFiles      []HomeFile
	// Persist lists the folders and files of the agent's saved state (spec
	// 12.1, plan ruling T15): paths below the guest home, written "~/...".
	Persist []string
	// Volumes are the further folders (ruling L5 of M5 wave 12), bound
	// read-only. On the wire only when not empty (protocol 4).
	Volumes []Volume
	// ForwardPorts are the guest TCP ports the host may forward to (ruling
	// M1 of M5 wave 13); the guest refuses a forwarded connection to any
	// other port. On the wire only when not empty (protocol 5).
	ForwardPorts []int64
}

// MaxForwardPorts is the most forwarded ports a run has (ruling M1).
const MaxForwardPorts = 16

// Volume is one further folder of ConfigureRun: the share's sub-folder that
// holds the copy, volumes/<n> with n from 1, and the guest path it is bound
// onto, read-only.
type Volume struct {
	Subpath   string
	MountPath string
}

// MaxVolumes is the most further folders a run has (ruling L5).
const MaxVolumes = 8

// VolumesFolder is the share's folder that holds the further folders.
const VolumesFolder = "volumes"

// VolumeSubpath is the share's sub-folder of the further folder at index,
// counted from 0.
func VolumeSubpath(index int) string {
	return fmt.Sprintf("%s/%d", VolumesFolder, index+1)
}

// RefusedMountRoots are places a folder may not be mounted on, at or below,
// nor above. The host chooses the mount paths; the guest does not let them
// hide the system. Mirrored in ControlMessage.swift. The workspace's mount
// path is checked against this list.
var RefusedMountRoots = []string{
	"/bin", "/boot", "/dev", "/etc", "/lib", "/lib64", "/proc", "/run", "/sbin", "/sys", "/usr",
	"/var/lib/aviary", "/mnt/share",
}

// VolumeRefusedMountRoots are refused for a further folder only, on top of
// RefusedMountRoots: /opt holds the guest's Node, /tmp is the guest's own, and
// /var holds /var/run, a link to /run. The workspace's rule stays as it was.
// Mirrored in ControlMessage.swift.
var VolumeRefusedMountRoots = []string{"/opt", "/tmp", "/var"}

// Overlaps reports whether a and b are equal or one lies below the other, by
// whole components of the cleaned paths.
func Overlaps(a, b string) bool {
	a, b = path.Clean(a), path.Clean(b)
	return within(a, b) || within(b, a)
}

func within(p, root string) bool {
	return p == root || root == "/" || strings.HasPrefix(p, root+"/")
}

// MountPathRefusal says why the mount path of a further folder is refused, or
// "" when it is not: the root folder, or an overlap with a refused root, a
// root refused for further folders, or the user's home. Compared by cleaned
// path components.
func MountPathRefusal(p, home string) string {
	if path.Clean(p) == "/" {
		return "is the root folder"
	}
	roots := append([]string{home}, RefusedMountRoots...)
	for _, r := range append(roots, VolumeRefusedMountRoots...) {
		if Overlaps(p, r) {
			return "overlaps " + r
		}
	}
	return ""
}

// StartAgent starts the agent with these terminal settings.
type StartAgent struct {
	Columns int64
	Rows    int64
	Term    string
	Stdin   string
	Stdout  string
	Stderr  string
}

// Signal asks the guest to signal the agent's process group. Name is one of
// the SignalName constants.
type Signal struct {
	Name string
}

// AgentExited reports that the agent has ended.
type AgentExited struct {
	// Code is the exit code, 0 to 255; 0 when a signal ended the agent.
	Code int64
	// Signal is the Linux signal number that ended the agent, or 0.
	Signal int64
}

// Flush asks the guest, right before the host takes a checkpoint, to freeze
// what is left of the run's processes and to sync the share (spec 9.5 and
// 14.3, plan ruling H3). Token is echoed in Flushed.
type Flush struct {
	// Token is an identifier of at most IdentifierBytes. Spec is silent:
	// its form; it is checked as the other identifiers are.
	Token string
}

// Flushed is the guest's answer to Flush.
type Flushed struct {
	// Token is the token of the Flush it answers.
	Token string
	// Frozen is the number of processes the guest stopped, 0 to FrozenMax.
	// Spec is silent: spec 14.3 names the token only (plan ruling H3).
	Frozen int64
	// Synced is whether syncfs on the share worked.
	Synced bool
}

func (ConfigureRun) Type() string { return "configureRun" }
func (StartAgent) Type() string   { return "startAgent" }
func (Signal) Type() string       { return "signal" }
func (AgentExited) Type() string  { return "agentExited" }
func (Flush) Type() string        { return "flush" }
func (Flushed) Type() string      { return "flushed" }

func (ConfigureRun) hostControl() {}
func (StartAgent) hostControl()   {}
func (Signal) hostControl()       {}
func (AgentExited) guestControl() {}
func (Flush) hostControl()        {}
func (Flushed) guestControl()     {}

func stringsValue(list []string) value {
	out := make([]value, 0, len(list))
	for _, s := range list {
		out = append(out, stringValue(s))
	}
	return arrayValue(out)
}

func (m ConfigureRun) members() map[string]value {
	env := make(map[string]value, len(m.Environment))
	for name, v := range m.Environment {
		env[name] = stringValue(v)
	}
	files := make([]value, 0, len(m.HomeFiles))
	for _, f := range m.HomeFiles {
		files = append(files, objectValue(map[string]value{
			"path": stringValue(f.Path),
			"mode": stringValue(f.Mode),
			"data": stringValue(base64.StdEncoding.EncodeToString(f.Data)),
		}))
	}
	out := map[string]value{
		"runId":            stringValue(m.RunID),
		"filesystemMode":   stringValue(m.FilesystemMode),
		"shareTag":         stringValue(m.ShareTag),
		"mountPath":        stringValue(m.MountPath),
		"workspaceSubpath": stringValue(m.WorkspaceSubpath),
		"guestUser": objectValue(map[string]value{
			"name": stringValue(m.GuestUser.Name),
			"uid":  intValue(m.GuestUser.UID),
			"gid":  intValue(m.GuestUser.GID),
			"home": stringValue(m.GuestUser.Home),
		}),
		"workingFolder":  stringValue(m.WorkingFolder),
		"environment":    objectValue(env),
		"argv":           stringsValue(m.Argv),
		"caCertificate":  stringValue(m.CACertificate),
		"vmLocalFolders": stringsValue(m.VMLocalFolders),
		"homeFiles":      arrayValue(files),
		"persist":        stringsValue(m.Persist),
	}
	if len(m.Volumes) > 0 {
		list := make([]value, 0, len(m.Volumes))
		for _, v := range m.Volumes {
			list = append(list, objectValue(map[string]value{
				"subpath":   stringValue(v.Subpath),
				"mountPath": stringValue(v.MountPath),
			}))
		}
		out["volumes"] = arrayValue(list)
	}
	if len(m.ForwardPorts) > 0 {
		list := make([]value, 0, len(m.ForwardPorts))
		for _, p := range m.ForwardPorts {
			list = append(list, intValue(p))
		}
		out["forwardPorts"] = arrayValue(list)
	}
	return out
}

func (m StartAgent) members() map[string]value {
	return map[string]value{
		"columns": intValue(m.Columns),
		"rows":    intValue(m.Rows),
		"term":    stringValue(m.Term),
		"stdin":   stringValue(m.Stdin),
		"stdout":  stringValue(m.Stdout),
		"stderr":  stringValue(m.Stderr),
	}
}

func (m Signal) members() map[string]value {
	return map[string]value{"name": stringValue(m.Name)}
}

func (m AgentExited) members() map[string]value {
	return map[string]value{"code": intValue(m.Code), "signal": intValue(m.Signal)}
}

func (m Flush) members() map[string]value {
	return map[string]value{"token": stringValue(m.Token)}
}

func (m Flushed) members() map[string]value {
	return map[string]value{
		"token":  stringValue(m.Token),
		"frozen": intValue(m.Frozen),
		"synced": {kind: kindBool, b: m.Synced},
	}
}

// Validate checks every field against the schema and the limits.
func (m ConfigureRun) Validate() error {
	c := newCheck(contextHostControl, m)
	if err := firstError(
		c.str(m.RunID, "runId", identifier, IdentifierBytes, false),
		c.literal(m.FilesystemMode, "filesystemMode", FilesystemModeIsolated),
		c.literal(m.ShareTag, "shareTag", ShareTagValue),
		c.str(m.MountPath, "mountPath", cleanAbsolutePath, PathBytes, false),
		c.literal(m.WorkspaceSubpath, "workspaceSubpath", WorkspaceSubpathValue),
		c.str(m.GuestUser.Name, "guestUser", userName, UserNameBytes, false),
		c.integer(m.GuestUser.UID, "guestUser uid", UserIDMin, UserIDMax),
		c.integer(m.GuestUser.GID, "guestUser gid", UserIDMin, UserIDMax),
		c.str(m.GuestUser.Home, "guestUser home", cleanAbsolutePath, PathBytes, false),
		c.str(m.WorkingFolder, "workingFolder", cleanAbsolutePath, PathBytes, false),
	); err != nil {
		return err
	}
	// A prefix by whole components: /a/bc is not below /a/b.
	root := strings.Split(m.MountPath[1:], "/")
	work := strings.Split(m.WorkingFolder[1:], "/")
	if len(work) < len(root) || !slices.Equal(work[:len(root)], root) {
		return refuse(c.context, `"workingFolder" is not the mount path or below it`)
	}
	if err := c.count(len(m.Environment), "environment", EnvironmentEntries); err != nil {
		return err
	}
	names := make([]string, 0, len(m.Environment))
	for name := range m.Environment {
		names = append(names, name)
	}
	slices.Sort(names)
	for _, name := range names {
		if err := firstError(
			c.str(name, "environment", environmentName, EnvironmentNameBytes, false),
			c.str(m.Environment[name], "environment", singleLine, EnvironmentValueBytes, true),
		); err != nil {
			return err
		}
	}
	if err := c.count(len(m.Argv), "argv", ArgvEntries); err != nil {
		return err
	}
	if len(m.Argv) == 0 {
		return refuse(c.context, `"argv" has no entry`)
	}
	for i, a := range m.Argv {
		// The program may not be empty; a later argument may be. An argument
		// goes to exec as it is, so it may hold line breaks and tabs; other controls stay refused.
		if err := c.str(a, "argv", multiLine, ArgumentBytes, i > 0); err != nil {
			return err
		}
	}
	if err := firstError(
		c.str(m.CACertificate, "caCertificate", noNUL, CACertificateBytes, true),
		c.count(len(m.VMLocalFolders), "vmLocalFolders", VMLocalFolders),
	); err != nil {
		return err
	}
	seen := map[string]bool{}
	for _, folder := range m.VMLocalFolders {
		if err := c.str(folder, "vmLocalFolders", cleanRelativePath, RelativePathBytes, false); err != nil {
			return err
		}
		if seen[folder] {
			return refuse(c.context, `"vmLocalFolders" names a folder twice`)
		}
		seen[folder] = true
	}
	if err := m.validateHomeFiles(c); err != nil {
		return err
	}
	if err := ValidatePersist(c.context, m.Persist); err != nil {
		return err
	}
	if err := m.validateVolumes(c); err != nil {
		return err
	}
	return m.validateForwardPorts(c)
}

// validateForwardPorts checks the forwarded ports: at most MaxForwardPorts,
// each from 1 to 65535, none twice.
func (m ConfigureRun) validateForwardPorts(c check) error {
	if err := c.count(len(m.ForwardPorts), "forwardPorts", MaxForwardPorts); err != nil {
		return err
	}
	seen := map[int64]bool{}
	for _, p := range m.ForwardPorts {
		if err := c.integer(p, "forwardPorts", ForwardPortMin, ForwardPortMax); err != nil {
			return err
		}
		if seen[p] {
			return refuse(c.context, `"forwardPorts" names port %d twice`, p)
		}
		seen[p] = true
	}
	return nil
}

// validateVolumes checks the further folders: at most MaxVolumes; entry n
// (from 1) has the sub-folder volumes/<n>; each mount path is clean and
// absolute, passes MountPathRefusal, and overlaps neither the workspace's
// mount path nor another entry.
func (m ConfigureRun) validateVolumes(c check) error {
	if err := c.count(len(m.Volumes), "volumes", MaxVolumes); err != nil {
		return err
	}
	for i, v := range m.Volumes {
		if v.Subpath != VolumeSubpath(i) {
			return refuse(c.context, `"volumes" entry %d has the sub-folder %s, not %s`,
				i+1, quoted(v.Subpath), quoted(VolumeSubpath(i)))
		}
		if err := c.str(v.MountPath, "volumes", cleanAbsolutePath, PathBytes, false); err != nil {
			return err
		}
		if why := MountPathRefusal(v.MountPath, m.GuestUser.Home); why != "" {
			return refuse(c.context, `a "volumes" mount path %s`, why)
		}
		if Overlaps(v.MountPath, m.MountPath) {
			return refuse(c.context, `a "volumes" mount path overlaps the workspace's mount path`)
		}
		for _, o := range m.Volumes[:i] {
			if Overlaps(v.MountPath, o.MountPath) {
				return refuse(c.context, `two "volumes" mount paths overlap`)
			}
		}
	}
	return nil
}

func (m ConfigureRun) validateHomeFiles(c check) error {
	if err := c.count(len(m.HomeFiles), "homeFiles", HomeFiles); err != nil {
		return err
	}
	total := 0
	seen := map[string]bool{}
	for _, f := range m.HomeFiles {
		if err := c.str(f.Path, "homeFiles", cleanRelativePath, RelativePathBytes, false); err != nil {
			return err
		}
		if !ValidHomeFileMode(f.Mode) {
			return refuse(c.context, `"homeFiles" has a mode that is not %d octal digits starting with 0`,
				HomeFileModeDigits)
		}
		total += len(f.Data)
		if seen[f.Path] {
			return refuse(c.context, `"homeFiles" names a path twice`)
		}
		seen[f.Path] = true
	}
	if total > HomeFilesBytes {
		return refuse(c.context, `"homeFiles" hold %d bytes, more than %d`, total, HomeFilesBytes)
	}
	return nil
}

// ValidHomeFileMode reports whether mode is HomeFileModeDigits octal digits
// and the first is 0: no setuid, setgid or sticky bit.
func ValidHomeFileMode(mode string) bool {
	if len(mode) != HomeFileModeDigits || mode[0] != '0' {
		return false
	}
	for i := 1; i < len(mode); i++ {
		if mode[i] < '0' || mode[i] > '7' {
			return false
		}
	}
	return true
}

// Validate checks every field against the schema and the limits.
func (m StartAgent) Validate() error {
	c := newCheck(contextHostControl, m)
	return firstError(
		c.integer(m.Columns, "columns", TerminalDimensionMin, TerminalDimensionMax),
		c.integer(m.Rows, "rows", TerminalDimensionMin, TerminalDimensionMax),
		c.str(m.Term, "term", identifier, TermBytes, false),
		c.choice(m.Stdin, "stdin", AgentStreamTTY, AgentStreamPipe),
		c.choice(m.Stdout, "stdout", AgentStreamTTY, AgentStreamPipe),
		c.choice(m.Stderr, "stderr", AgentStreamTTY, AgentStreamPipe),
	)
}

// Validate checks that the name is one the protocol knows.
func (m Signal) Validate() error {
	return newCheck(contextHostControl, m).choice(m.Name, "name",
		SignalNameTERM, SignalNameINT, SignalNameHUP, SignalNameQUIT, SignalNameKILL)
}

// Validate checks the ranges of code and signal.
func (m AgentExited) Validate() error {
	c := newCheck(contextGuestControl, m)
	return firstError(
		c.integer(m.Code, "code", 0, AgentExitCodeMax),
		c.integer(m.Signal, "signal", 0, AgentSignalMax),
	)
}

// Validate checks the token.
func (m Flush) Validate() error {
	return newCheck(contextHostControl, m).str(m.Token, "token", identifier, IdentifierBytes, false)
}

// Validate checks the token and the range of frozen.
func (m Flushed) Validate() error {
	c := newCheck(contextGuestControl, m)
	return firstError(
		c.str(m.Token, "token", identifier, IdentifierBytes, false),
		c.integer(m.Frozen, "frozen", 0, FrozenMax),
	)
}

func (f *fields) boolean(key string) bool {
	v, _ := f.get(key, kindBool, "a boolean")
	return v.b
}

func (c check) literal(v, field, expected string) error {
	if v != expected {
		return refuse(c.context, "%q is %s, not %s", field, quoted(v), quoted(expected))
	}
	return nil
}

func (c check) choice(v, field string, options ...string) error {
	if !slices.Contains(options, v) {
		return refuse(c.context, "%q is %s, not one of %s", field, quoted(v), strings.Join(options, ", "))
	}
	return nil
}

// Decoding.

func decodeConfigureRun(members map[string]value, typ string) (ConfigureRun, error) {
	keys := []string{"runId", "filesystemMode", "shareTag", "mountPath",
		"workspaceSubpath", "guestUser", "workingFolder", "environment", "argv",
		"caCertificate", "vmLocalFolders", "homeFiles", "persist"}
	// Protocol 4: volumes is present only when the list is not empty.
	_, hasVolumes := members["volumes"]
	if hasVolumes {
		keys = append(keys, "volumes")
	}
	// Protocol 5: forwardPorts is present only when the list is not empty.
	_, hasForward := members["forwardPorts"]
	if hasForward {
		keys = append(keys, "forwardPorts")
	}
	f := newFields(members, typ, keys...)
	var m ConfigureRun
	m.RunID = f.string("runId")
	m.FilesystemMode = f.string("filesystemMode")
	m.ShareTag = f.string("shareTag")
	m.MountPath = f.string("mountPath")
	m.WorkspaceSubpath = f.string("workspaceSubpath")
	if u := f.object("guestUser", "name", "uid", "gid", "home"); u != nil {
		m.GuestUser = GuestUser{
			Name: u.string("name"), UID: u.integer("uid"), GID: u.integer("gid"), Home: u.string("home"),
		}
		if u.err != nil && f.err == nil {
			f.err = u.err
		}
	}
	m.WorkingFolder = f.string("workingFolder")
	m.Environment = f.stringMap("environment", EnvironmentEntries)
	m.Argv = f.strings("argv", ArgvEntries)
	m.CACertificate = f.string("caCertificate")
	m.VMLocalFolders = f.strings("vmLocalFolders", VMLocalFolders)
	m.HomeFiles = f.homeFiles("homeFiles", HomeFiles)
	m.Persist = f.strings("persist", PersistEntries)
	if hasVolumes {
		m.Volumes = f.volumes("volumes", MaxVolumes)
		if f.err == nil && len(m.Volumes) == 0 {
			f.err = refuse(typ, `"volumes" is present but empty`)
		}
	}
	if hasForward {
		m.ForwardPorts = f.integers("forwardPorts", MaxForwardPorts)
		if f.err == nil && len(m.ForwardPorts) == 0 {
			f.err = refuse(typ, `"forwardPorts" is present but empty`)
		}
	}
	return m, f.err
}

func (f *fields) volumes(key string, limit int) []Volume {
	out := []Volume{}
	f.objects(key, limit, []string{"subpath", "mountPath"}, func(g *fields) {
		out = append(out, Volume{Subpath: g.string("subpath"), MountPath: g.string("mountPath")})
	})
	if f.err != nil {
		return nil
	}
	return out
}

func (f *fields) integers(key string, limit int) []int64 {
	out := []int64{}
	for _, e := range f.array(key, limit) {
		if e.kind != kindInteger {
			f.wrongKind(key, e, "a list of numbers")
			return nil
		}
		out = append(out, e.n)
	}
	if f.err != nil {
		return nil
	}
	return out
}

func decodeStartAgent(members map[string]value, typ string) (StartAgent, error) {
	f := newFields(members, typ, "columns", "rows", "term", "stdin", "stdout", "stderr")
	m := StartAgent{
		Columns: f.integer("columns"), Rows: f.integer("rows"), Term: f.string("term"),
		Stdin: f.string("stdin"), Stdout: f.string("stdout"), Stderr: f.string("stderr"),
	}
	return m, f.err
}

// object reads a member that is an object with exactly the given names.
func (f *fields) object(key string, keys ...string) *fields {
	v, ok := f.get(key, kindObject, "an object")
	if !ok {
		return nil
	}
	g := newFields(v.obj, f.context+" "+key, keys...)
	if g.err != nil {
		f.err = g.err
		return nil
	}
	return g
}

func (f *fields) strings(key string, limit int) []string {
	out := []string{}
	for _, e := range f.array(key, limit) {
		if e.kind != kindString {
			f.wrongKind(key, e, "a list of strings")
			return nil
		}
		out = append(out, e.s)
	}
	if f.err != nil {
		return nil
	}
	return out
}

func (f *fields) homeFiles(key string, limit int) []HomeFile {
	out := []HomeFile{}
	f.objects(key, limit, []string{"path", "mode", "data"}, func(g *fields) {
		path, mode := g.string("path"), g.string("mode")
		data := g.base64("data")
		out = append(out, HomeFile{Path: path, Mode: mode, Data: data})
	})
	if f.err != nil {
		return nil
	}
	return out
}

// base64 reads canonical base64: the standard alphabet with padding, no line
// breaks, and only the one encoding of each content.
func (f *fields) base64(key string) []byte {
	text := f.string(key)
	if f.err != nil {
		return nil
	}
	data, err := base64.StdEncoding.DecodeString(text)
	if err != nil || base64.StdEncoding.EncodeToString(data) != text {
		f.err = refuse(f.context, "%q is not canonical base64", key)
		return nil
	}
	return append([]byte{}, data...)
}
