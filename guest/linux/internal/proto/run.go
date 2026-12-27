package proto

import (
	"encoding/base64"
	"fmt"
	"path"
	"slices"
	"strings"
	"unicode/utf8"
)

// The control messages of run VMs.
//
// configureRun, startAgent and signal go from the host to the guest;
// agentExited goes from the guest to the host. They follow the rules of the
// other control messages: one JSON object, every field required, nothing
// unknown. The Swift side is ControlMessage.swift; the fixtures bind both.

// FilesystemModeIsolated is the Isolated workspace.
const FilesystemModeIsolated = "isolated"

// FilesystemModeDirect is Direct mount: the share is the project folder itself.
const FilesystemModeDirect = "direct"

// MaxProtectedPaths limits the entries of protectedPaths in configureRun.
const MaxProtectedPaths = 64

// ProtectedPathBytes limits one entry of protectedPaths.
const ProtectedPathBytes = 255

// ShareTagValue is the value shareTag must have.
const ShareTagValue = "share"

// WorkspaceSubpathValue is the value workspaceSubpath must have.
const WorkspaceSubpathValue = "workspace"

// The two kinds of a standard stream of the agent.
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

// MaxSSHKeyBytes limits the authorized key of the SSH gate.
const MaxSSHKeyBytes = 512

// SSHKeyPrefix starts every authorized key the guest accepts.
const SSHKeyPrefix = "ssh-ed25519 "

// SSHConfig is the SSH gate of a run.
type SSHConfig struct {
	// AuthorizedKey is one OpenSSH public key line.
	AuthorizedKey string `json:"authorizedKey"`
}

// Validate checks the key: one line, an ed25519 key, at most MaxSSHKeyBytes,
// no control character.
func (s SSHConfig) Validate() error {
	k := s.AuthorizedKey
	if !utf8.ValidString(k) || len(k) == 0 || len(k) > MaxSSHKeyBytes {
		return refuse(contextHostControl, `"ssh authorizedKey" is empty, too long or not UTF-8`)
	}
	if !strings.HasPrefix(k, SSHKeyPrefix) || len(k) == len(SSHKeyPrefix) {
		return refuse(contextHostControl, `"ssh authorizedKey" is not an ssh-ed25519 key`)
	}
	for _, r := range k {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) {
			return refuse(contextHostControl, `"ssh authorizedKey" holds a control character or a line break`)
		}
	}
	return nil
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
	// CACertificate is PEM text. Empty when there is none.
	CACertificate string
	// VMLocalFolders are paths relative to MountPath, bound to empty folders
	// on the VM's own disk.
	VMLocalFolders []string
	HomeFiles      []HomeFile
	// Persist lists the folders and files of the agent's saved state: paths below the guest home, written "~/...".
	Persist []string
	// Volumes are the further folders, bound
	// read-only. On the wire only when not empty (protocol 4).
	Volumes []Volume
	// ForwardPorts are the guest TCP ports the host may forward to; the guest refuses a forwarded connection to any
	// other port. On the wire only when not empty (protocol 5).
	ForwardPorts []int64
	// SystemFiles are root-owned files below /etc/. On the wire only when not empty (protocol 6).
	SystemFiles []SystemFile
	// ContextFiles are the context entries the host may list and read. On the wire only when not empty (protocol 6).
	ContextFiles []ContextFile
	// ProtectedPaths are the paths, relative to MountPath, that the guest
	// binds read-only in a Direct mount run.
	// Only with FilesystemModeDirect; on the wire only when not empty
	// (protocol 11).
	ProtectedPaths []string
	// SSH switches on the SSH gate. On the wire only
	// when set (protocol 12).
	SSH *SSHConfig `json:"ssh,omitempty"`
	// DirectRoots are the Mac folders of a Direct mount run of several roots, each bound at its own Mac path. Only with
	// FilesystemModeDirect; MountPath is the first root's. On the wire only
	// when not empty (protocol 12).
	DirectRoots []DirectRoot
	// ContainersOff is set when the run's feature switch turns containers
	// off: the guest leaves out the user's Podman
	// socket and makes the container programs root-only. On the wire only
	// when set (protocol 14); absent means containers on, as before.
	ContainersOff bool
	// SSHAgent makes the guest open the SSH agent socket and set
	// SSH_AUTH_SOCK. On the wire only when set (protocol
	// 17); absent means off.
	SSHAgent bool
	// AgentForm is what the guest must know of the agent, as JSON text; the
	// package agentform reads it. On the wire only when not empty (protocol 19).
	AgentForm []byte
}

// MaxDirectRoots is the most Direct mount roots a run has.
const MaxDirectRoots = 32

// DirectRootsBase is the folder every Direct mount root of several lies below.
const DirectRootsBase = "/Users/"

// DirectRootSubpath is the share's sub-folder of the root at index (from 0).
func DirectRootSubpath(index int) string { return fmt.Sprintf("root%d", index) }

// DirectRoot is one Mac folder of a multi-root Direct mount run: the share's
// sub-folder root<N> and the guest path it is bound onto, read-write.
type DirectRoot struct {
	Subpath   string
	MountPath string
	// Writable are absolute folders at or below MountPath that start
	// read-write; the rest of the root is read-only.
	// On the wire only when not empty.
	Writable []string
}

// MaxWritablePerRoot limits the writable folders of one direct root.
const MaxWritablePerRoot = 64

// MaxForwardPorts is the most forwarded ports a run has.
const MaxForwardPorts = 16

// SystemFile is one root-owned file the guest writes below /etc/ before the
// agent starts.
type SystemFile struct {
	// Path is absolute, clean, below /etc/.
	Path string
	// Mode is SystemFileModeShared or SystemFileModePrivate.
	Mode string
	// Data is the content. On the wire it is canonical base64.
	Data []byte
}

// The modes a system file may have.
const (
	SystemFileModeShared  = "0644"
	SystemFileModePrivate = "0600"
)

// The folders a context entry's path is relative to.
const (
	ContextBaseHome      = "home"
	ContextBaseWorkspace = "workspace"
)

// ContextFile is one context entry: a file or a folder the host may list and
// read by ID. No path comes from the client.
type ContextFile struct {
	// ID is lowercase ASCII letters, digits and '-', 1 to ContextIDBytes.
	ID string
	// Base is ContextBaseHome or ContextBaseWorkspace.
	Base string
	// Path is clean and relative to Base.
	Path string
	// Folder is true for a folder, false for a file.
	Folder bool
}

// The outcomes of a context request.
const (
	ContextStatusOK       = "ok"
	ContextStatusNotFound = "notFound"
	ContextStatusRefused  = "refused"
	ContextStatusFailed   = "failed"
)

// ContextList asks the guest to list the files of one context entry.
type ContextList struct {
	// Request is a number the answer echoes, 0 to MaxSafeInteger.
	Request int64
	// Entry is the ID of an entry of ConfigureRun.ContextFiles.
	Entry string
}

// ContextRead asks the guest for the start of one file of a context entry,
// by its number in the entry's listing.
type ContextRead struct {
	Request int64
	Entry   string
	// Index is 0 to ContextIndexMax.
	Index int64
}

// ContextListedFile is one file of a ContextListed.
type ContextListedFile struct {
	// Name is clean and relative to the entry, or empty when the entry is a
	// file.
	Name string
	Size int64
}

// ContextListed is the guest's answer to ContextList.
type ContextListed struct {
	Request int64
	// Status is one of the ContextStatus constants.
	Status string
	// Files is empty unless Status is ContextStatusOK; at most
	// ContextListFiles.
	Files []ContextListedFile
}

// ContextData is the guest's answer to ContextRead: the start of one file
// and its full size.
type ContextData struct {
	Request int64
	Status  string
	// Size is the file's full size; 0 unless Status is ContextStatusOK.
	Size int64
	// Data is at most ContextDataBytes of the file's start, never longer than
	// Size; empty unless Status is ContextStatusOK.
	Data []byte
	// Truncated is true exactly when Data is shorter than Size.
	Truncated bool
}

// Volume is one further folder of ConfigureRun: the share's sub-folder that
// holds the copy, volumes/<n> with n from 1, and the guest path it is bound
// onto, read-only.
type Volume struct {
	Subpath   string
	MountPath string
}

// MaxVolumes is the most further folders a run has.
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
// what is left of the run's processes and to sync the share. Token is echoed in Flushed.
type Flush struct {
	// Token is an identifier of at most IdentifierBytes. Its form; it is checked as the other identifiers are.
	Token string
}

// Flushed is the guest's answer to Flush.
type Flushed struct {
	// Token is the token of the Flush it answers.
	Token string
	// Frozen is the number of processes the guest stopped, 0 to FrozenMax.
	// Only the token is named.
	Frozen int64
	// Synced is whether syncfs worked on the share and on the VM's own disk
	// (root and home).
	Synced bool
}

func (ConfigureRun) Type() string  { return "configureRun" }
func (StartAgent) Type() string    { return "startAgent" }
func (Signal) Type() string        { return "signal" }
func (AgentExited) Type() string   { return "agentExited" }
func (Flush) Type() string         { return "flush" }
func (Flushed) Type() string       { return "flushed" }
func (ContextList) Type() string   { return "contextList" }
func (ContextRead) Type() string   { return "contextRead" }
func (ContextListed) Type() string { return "contextListed" }
func (ContextData) Type() string   { return "contextData" }

func (ConfigureRun) hostControl()   {}
func (StartAgent) hostControl()     {}
func (Signal) hostControl()         {}
func (AgentExited) guestControl()   {}
func (Flush) hostControl()          {}
func (Flushed) guestControl()       {}
func (ContextList) hostControl()    {}
func (ContextRead) hostControl()    {}
func (ContextListed) guestControl() {}
func (ContextData) guestControl()   {}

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
	if len(m.SystemFiles) > 0 {
		list := make([]value, 0, len(m.SystemFiles))
		for _, f := range m.SystemFiles {
			list = append(list, objectValue(map[string]value{
				"path": stringValue(f.Path),
				"mode": stringValue(f.Mode),
				"data": stringValue(base64.StdEncoding.EncodeToString(f.Data)),
			}))
		}
		out["systemFiles"] = arrayValue(list)
	}
	if len(m.ContextFiles) > 0 {
		list := make([]value, 0, len(m.ContextFiles))
		for _, f := range m.ContextFiles {
			list = append(list, objectValue(map[string]value{
				"id":     stringValue(f.ID),
				"base":   stringValue(f.Base),
				"path":   stringValue(f.Path),
				"folder": {kind: kindBool, b: f.Folder},
			}))
		}
		out["contextFiles"] = arrayValue(list)
	}
	if len(m.ProtectedPaths) > 0 {
		out["protectedPaths"] = stringsValue(m.ProtectedPaths)
	}
	if len(m.DirectRoots) > 0 {
		list := make([]value, 0, len(m.DirectRoots))
		for _, r := range m.DirectRoots {
			obj := map[string]value{
				"subpath":   stringValue(r.Subpath),
				"mountPath": stringValue(r.MountPath),
			}
			if len(r.Writable) > 0 {
				obj["writable"] = stringsValue(r.Writable)
			}
			list = append(list, objectValue(obj))
		}
		out["directRoots"] = arrayValue(list)
	}
	if m.SSH != nil {
		out["ssh"] = objectValue(map[string]value{"authorizedKey": stringValue(m.SSH.AuthorizedKey)})
	}
	if m.ContainersOff {
		out["containersOff"] = boolValue(true)
	}
	if m.SSHAgent {
		out["sshAgent"] = boolValue(true)
	}
	if len(m.AgentForm) > 0 {
		out["agentForm"] = stringValue(base64.StdEncoding.EncodeToString(m.AgentForm))
	}
	return out
}

func (m ContextList) members() map[string]value {
	return map[string]value{"request": intValue(m.Request), "entry": stringValue(m.Entry)}
}

func (m ContextRead) members() map[string]value {
	return map[string]value{
		"request": intValue(m.Request), "entry": stringValue(m.Entry), "index": intValue(m.Index),
	}
}

func (m ContextListed) members() map[string]value {
	files := make([]value, 0, len(m.Files))
	for _, f := range m.Files {
		files = append(files, objectValue(map[string]value{
			"name": stringValue(f.Name), "size": intValue(f.Size),
		}))
	}
	return map[string]value{
		"request": intValue(m.Request), "status": stringValue(m.Status), "files": arrayValue(files),
	}
}

func (m ContextData) members() map[string]value {
	return map[string]value{
		"request":   intValue(m.Request),
		"status":    stringValue(m.Status),
		"size":      intValue(m.Size),
		"data":      stringValue(base64.StdEncoding.EncodeToString(m.Data)),
		"truncated": {kind: kindBool, b: m.Truncated},
	}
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
		c.choice(m.FilesystemMode, "filesystemMode", FilesystemModeIsolated, FilesystemModeDirect),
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
	if len(m.DirectRoots) == 0 && (len(work) < len(root) || !slices.Equal(work[:len(root)], root)) {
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
	if err := m.validateForwardPorts(c); err != nil {
		return err
	}
	if len(m.AgentForm) > AgentFormBytes {
		return refuse(c.context, `"agentForm" holds %d bytes, more than %d`, len(m.AgentForm), AgentFormBytes)
	}
	if err := m.validateSystemFiles(c); err != nil {
		return err
	}
	if err := m.validateContextFiles(c); err != nil {
		return err
	}
	if m.SSH != nil {
		if err := m.SSH.Validate(); err != nil {
			return err
		}
	}
	if err := m.validateDirectRoots(c); err != nil {
		return err
	}
	return m.validateProtectedPaths(c)
}

// validateDirectRoots checks the directRoots: only
// with FilesystemModeDirect and no volumes; at most MaxDirectRoots; entry n
// (from 0) has the sub-folder root<n> and a clean absolute path below
// /Users/; none overlaps another; the first is MountPath; the working folder
// is in one of them.
func (m ConfigureRun) validateDirectRoots(c check) error {
	roots := m.DirectRoots
	if len(roots) == 0 {
		return nil
	}
	if m.FilesystemMode != FilesystemModeDirect {
		return refuse(c.context, `"directRoots" is set for a run that is not direct`)
	}
	if len(m.Volumes) > 0 {
		return refuse(c.context, `"directRoots" and "volumes" are both set`)
	}
	if err := c.count(len(roots), "directRoots", MaxDirectRoots); err != nil {
		return err
	}
	for i, r := range roots {
		if r.Subpath != DirectRootSubpath(i) {
			return refuse(c.context, `"directRoots" entry %d has the sub-folder %s, not %s`,
				i+1, quoted(r.Subpath), quoted(DirectRootSubpath(i)))
		}
		if err := c.str(r.MountPath, "directRoots", cleanAbsolutePath, PathBytes, false); err != nil {
			return err
		}
		if !strings.HasPrefix(r.MountPath, DirectRootsBase) || len(r.MountPath) <= len(DirectRootsBase) {
			return refuse(c.context, `a "directRoots" mount path is not below "/Users/"`)
		}
		for _, o := range roots[:i] {
			if Overlaps(r.MountPath, o.MountPath) {
				return refuse(c.context, `two "directRoots" mount paths overlap`)
			}
		}
		if err := c.count(len(r.Writable), "writable", MaxWritablePerRoot); err != nil {
			return err
		}
		for _, w := range r.Writable {
			if err := c.str(w, "writable", cleanAbsolutePath, PathBytes, false); err != nil {
				return err
			}
			if !within(w, r.MountPath) {
				return refuse(c.context, `a "writable" folder is not in its root`)
			}
		}
	}
	if roots[0].MountPath != m.MountPath {
		return refuse(c.context, `"mountPath" is not the first of "directRoots"`)
	}
	for _, r := range roots {
		if within(m.WorkingFolder, r.MountPath) {
			return nil
		}
	}
	return refuse(c.context, `"workingFolder" is not in any of "directRoots"`)
}

// validateProtectedPaths checks the protected paths: only with FilesystemModeDirect; at most MaxProtectedPaths; each a
// clean relative path of at most ProtectedPathBytes, none twice. A direct run
// has no VM-local folders.
func (m ConfigureRun) validateProtectedPaths(c check) error {
	if len(m.ProtectedPaths) > 0 && m.FilesystemMode != FilesystemModeDirect {
		return refuse(c.context, `"protectedPaths" is set for a run that is not direct`)
	}
	// A Direct mount run binds nothing into the project: a VM-local folder
	// would make an empty folder in the person's own project. It also keeps the worst case within one frame.
	if len(m.VMLocalFolders) > 0 && m.FilesystemMode == FilesystemModeDirect {
		return refuse(c.context, `"vmLocalFolders" is set for a direct run`)
	}
	if err := c.count(len(m.ProtectedPaths), "protectedPaths", MaxProtectedPaths); err != nil {
		return err
	}
	seen := map[string]bool{}
	for _, p := range m.ProtectedPaths {
		if err := c.str(p, "protectedPaths", cleanRelativePath, ProtectedPathBytes, false); err != nil {
			return err
		}
		if seen[p] {
			return refuse(c.context, `"protectedPaths" names a path twice`)
		}
		seen[p] = true
	}
	return nil
}

// validateSystemFiles checks the system files: at most
// SystemFiles, SystemFilesBytes in all; each path clean, absolute, below
// /etc/, at most SystemFilePathBytes, none twice; each mode 0644 or 0600.
func (m ConfigureRun) validateSystemFiles(c check) error {
	if err := c.count(len(m.SystemFiles), "systemFiles", SystemFiles); err != nil {
		return err
	}
	total := 0
	seen := map[string]bool{}
	for _, f := range m.SystemFiles {
		if err := c.str(f.Path, "systemFiles", cleanAbsolutePath, SystemFilePathBytes, false); err != nil {
			return err
		}
		if !strings.HasPrefix(f.Path, "/etc/") {
			return refuse(c.context, `a "systemFiles" path is not below /etc/`)
		}
		if f.Mode != SystemFileModeShared && f.Mode != SystemFileModePrivate {
			return refuse(c.context, `a "systemFiles" mode is not 0644 or 0600`)
		}
		if seen[f.Path] {
			return refuse(c.context, `"systemFiles" names a path twice`)
		}
		seen[f.Path] = true
		total += len(f.Data)
	}
	if total > SystemFilesBytes {
		return refuse(c.context, `"systemFiles" hold %d bytes, more than %d`, total, SystemFilesBytes)
	}
	return nil
}

// validateContextFiles checks the context entries: at most
// ContextFiles; each id of contextID characters, none twice; each base home
// or workspace; each path clean and relative.
func (m ConfigureRun) validateContextFiles(c check) error {
	if err := c.count(len(m.ContextFiles), "contextFiles", ContextFiles); err != nil {
		return err
	}
	seen := map[string]bool{}
	for _, f := range m.ContextFiles {
		if err := firstError(
			c.str(f.ID, "contextFiles id", contextID, ContextIDBytes, false),
			c.choice(f.Base, "contextFiles base", ContextBaseHome, ContextBaseWorkspace),
			c.str(f.Path, "contextFiles path", cleanRelativePath, RelativePathBytes, false),
		); err != nil {
			return err
		}
		if seen[f.ID] {
			return refuse(c.context, `"contextFiles" names an id twice`)
		}
		seen[f.ID] = true
	}
	return nil
}

// Validate checks the request number and the entry id.
func (m ContextList) Validate() error {
	c := newCheck(contextHostControl, m)
	return firstError(
		c.integer(m.Request, "request", 0, MaxSafeInteger),
		c.str(m.Entry, "entry", contextID, ContextIDBytes, false),
	)
}

// Validate checks the request number, the entry id and the index.
func (m ContextRead) Validate() error {
	c := newCheck(contextHostControl, m)
	return firstError(
		c.integer(m.Request, "request", 0, MaxSafeInteger),
		c.str(m.Entry, "entry", contextID, ContextIDBytes, false),
		c.integer(m.Index, "index", 0, ContextIndexMax),
	)
}

func (c check) contextStatus(status string) error {
	return c.choice(status, "status",
		ContextStatusOK, ContextStatusNotFound, ContextStatusRefused, ContextStatusFailed)
}

// Validate checks the listing: at most ContextListFiles; each name clean and
// relative or empty, none twice; each size not negative; no file unless the
// status is ok.
func (m ContextListed) Validate() error {
	c := newCheck(contextGuestControl, m)
	if err := firstError(
		c.integer(m.Request, "request", 0, MaxSafeInteger),
		c.contextStatus(m.Status),
		c.count(len(m.Files), "files", ContextListFiles),
	); err != nil {
		return err
	}
	if m.Status != ContextStatusOK && len(m.Files) > 0 {
		return refuse(c.context, `"files" is not empty with a failed status`)
	}
	seen := map[string]bool{}
	for _, f := range m.Files {
		if err := firstError(
			c.str(f.Name, "files name", cleanRelativePath, RelativePathBytes, true),
			c.integer(f.Size, "files size", 0, MaxSafeInteger),
		); err != nil {
			return err
		}
		if seen[f.Name] {
			return refuse(c.context, `"files" names a file twice`)
		}
		seen[f.Name] = true
	}
	return nil
}

// ValidContextName reports whether name may be the name of a listed file of a
// folder entry: clean, relative, 1 to RelativePathBytes bytes. The guest skips
// a file whose name fails it.
func ValidContextName(name string) bool {
	return newCheck(contextGuestControl, ContextListed{}).
		str(name, "files name", cleanRelativePath, RelativePathBytes, false) == nil
}

// Validate checks the answer: data at most ContextDataBytes and not longer
// than size; truncated exactly when it is shorter; nothing but zeros and no
// data unless the status is ok.
func (m ContextData) Validate() error {
	c := newCheck(contextGuestControl, m)
	if err := firstError(
		c.integer(m.Request, "request", 0, MaxSafeInteger),
		c.contextStatus(m.Status),
		c.integer(m.Size, "size", 0, MaxSafeInteger),
	); err != nil {
		return err
	}
	if len(m.Data) > ContextDataBytes {
		return refuse(c.context, `"data" is more than %d bytes`, ContextDataBytes)
	}
	if m.Status != ContextStatusOK {
		if len(m.Data) > 0 || m.Size != 0 || m.Truncated {
			return refuse(c.context, "a failed status carries data")
		}
		return nil
	}
	if int64(len(m.Data)) > m.Size {
		return refuse(c.context, `"data" is longer than "size"`)
	}
	if m.Truncated != (int64(len(m.Data)) < m.Size) {
		return refuse(c.context, `"truncated" does not match "data" and "size"`)
	}
	return nil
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
	// Protocol 6: systemFiles and contextFiles are present only when not empty.
	_, hasSystem := members["systemFiles"]
	if hasSystem {
		keys = append(keys, "systemFiles")
	}
	_, hasContext := members["contextFiles"]
	if hasContext {
		keys = append(keys, "contextFiles")
	}
	// Protocol 11: protectedPaths is present only when not empty.
	_, hasProtected := members["protectedPaths"]
	if hasProtected {
		keys = append(keys, "protectedPaths")
	}
	// Protocol 12: ssh is present only when set.
	_, hasSSH := members["ssh"]
	if hasSSH {
		keys = append(keys, "ssh")
	}
	_, hasRoots := members["directRoots"]
	if hasRoots {
		keys = append(keys, "directRoots")
	}
	// Protocol 14: containersOff is present only when true.
	_, hasContainersOff := members["containersOff"]
	if hasContainersOff {
		keys = append(keys, "containersOff")
	}
	// Protocol 17: sshAgent is present only when true.
	_, hasSSHAgent := members["sshAgent"]
	if hasSSHAgent {
		keys = append(keys, "sshAgent")
	}
	// Protocol 19: agentForm is present only when not empty.
	_, hasAgentForm := members["agentForm"]
	if hasAgentForm {
		keys = append(keys, "agentForm")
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
	if hasSystem {
		m.SystemFiles = f.systemFiles("systemFiles", SystemFiles)
		if f.err == nil && len(m.SystemFiles) == 0 {
			f.err = refuse(typ, `"systemFiles" is present but empty`)
		}
	}
	if hasContext {
		m.ContextFiles = f.contextFiles("contextFiles", ContextFiles)
		if f.err == nil && len(m.ContextFiles) == 0 {
			f.err = refuse(typ, `"contextFiles" is present but empty`)
		}
	}
	if hasProtected {
		m.ProtectedPaths = f.strings("protectedPaths", MaxProtectedPaths)
		if f.err == nil && len(m.ProtectedPaths) == 0 {
			f.err = refuse(typ, `"protectedPaths" is present but empty`)
		}
	}
	if hasSSH {
		if g := f.object("ssh", "authorizedKey"); g != nil {
			m.SSH = &SSHConfig{AuthorizedKey: g.string("authorizedKey")}
			if g.err != nil && f.err == nil {
				f.err = g.err
			}
		}
	}
	if hasRoots {
		m.DirectRoots = f.directRoots("directRoots", MaxDirectRoots)
		if f.err == nil && len(m.DirectRoots) == 0 {
			f.err = refuse(typ, `"directRoots" is present but empty`)
		}
	}
	if hasContainersOff {
		m.ContainersOff = f.trueOnly("containersOff")
	}
	if hasSSHAgent {
		m.SSHAgent = f.trueOnly("sshAgent")
	}
	if hasAgentForm {
		m.AgentForm = f.base64Limit("agentForm", AgentFormBytes)
		if f.err == nil && len(m.AgentForm) == 0 {
			f.err = refuse(typ, `"agentForm" is present but empty`)
		}
	}
	return m, f.err
}

func (f *fields) directRoots(key string, limit int) []DirectRoot {
	out := []DirectRoot{}
	elements := f.array(key, limit)
	if f.err != nil {
		return nil
	}
	for _, e := range elements {
		if e.kind != kindObject {
			f.wrongKind(key, e, "a list of objects")
			return nil
		}
		keys := []string{"subpath", "mountPath"}
		_, hasWritable := e.obj["writable"]
		if hasWritable {
			keys = append(keys, "writable")
		}
		g := newFields(e.obj, f.context+" "+key, keys...)
		r := DirectRoot{Subpath: g.string("subpath"), MountPath: g.string("mountPath")}
		if hasWritable {
			r.Writable = g.strings("writable", MaxWritablePerRoot)
			if g.err == nil && len(r.Writable) == 0 {
				g.err = refuse(f.context, `"writable" is present but empty`)
			}
		}
		if g.err != nil {
			f.err = g.err
			return nil
		}
		out = append(out, r)
	}
	return out
}

func (f *fields) systemFiles(key string, limit int) []SystemFile {
	out := []SystemFile{}
	f.objects(key, limit, []string{"path", "mode", "data"}, func(g *fields) {
		path, mode := g.string("path"), g.string("mode")
		data := g.base64Limit("data", SystemFilesBytes)
		out = append(out, SystemFile{Path: path, Mode: mode, Data: data})
	})
	if f.err != nil {
		return nil
	}
	return out
}

func (f *fields) contextFiles(key string, limit int) []ContextFile {
	out := []ContextFile{}
	f.objects(key, limit, []string{"id", "base", "path", "folder"}, func(g *fields) {
		out = append(out, ContextFile{
			ID: g.string("id"), Base: g.string("base"), Path: g.string("path"), Folder: g.boolean("folder"),
		})
	})
	if f.err != nil {
		return nil
	}
	return out
}

func decodeContextListed(members map[string]value, typ string) (ContextListed, error) {
	f := newFields(members, typ, "request", "status", "files")
	m := ContextListed{Request: f.integer("request"), Status: f.string("status")}
	files := []ContextListedFile{}
	f.objects("files", ContextListFiles, []string{"name", "size"}, func(g *fields) {
		files = append(files, ContextListedFile{Name: g.string("name"), Size: g.integer("size")})
	})
	m.Files = files
	return m, f.err
}

func decodeContextData(members map[string]value, typ string) (ContextData, error) {
	f := newFields(members, typ, "request", "status", "size", "data", "truncated")
	m := ContextData{Request: f.integer("request"), Status: f.string("status"), Size: f.integer("size")}
	m.Data = f.base64Limit("data", ContextDataBytes)
	m.Truncated = f.boolean("truncated")
	return m, f.err
}

// base64Limit is base64 that refuses, before decoding, a text longer than
// limit bytes take.
func (f *fields) base64Limit(key string, limit int) []byte {
	text := f.string(key)
	if f.err != nil {
		return nil
	}
	if len(text) > (limit+2)/3*4 {
		f.err = refuse(f.context, "%q is more than %d bytes", key, limit)
		return nil
	}
	return f.base64(key)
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
