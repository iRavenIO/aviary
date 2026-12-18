package proto

import (
	"encoding/base64"
	"fmt"
	"io"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

// The control messages of spec 14.3 for M1, on port 1020 (amendment A1).
//
// Every message is one JSON object in one frame of type FrameTypeJSON. The
// object has a "type" member with the message name and one member per field,
// named in camelCase from the words of spec 14.3 (plan ruling R1). Every
// field is required. A missing field, an unknown field, an unknown type and
// a value of the wrong kind are refused. Both sides write canonical JSON
// (RFC 8785) and read any valid JSON.
//
// The run-VM messages configureRun, startAgent, signal, agentExited, flush and
// flushed are in run.go; restoreState and collectState, which start a
// transfer of saved agent state on the bulk channel, are in bulk.go. The last
// one of spec 14.3, sensorState, is later work and is refused as unknown.
//
// Integers are int64 everywhere, so a value from the wire is never cut down
// before it is checked.

const (
	contextGuestControl = "control, guest to host"
	contextHostControl  = "control, host to guest"
	contextGuestEvent   = "events, guest to host"
	contextAck          = "events, host to guest"
)

// Message is one JSON message carried in one frame of type FrameTypeJSON.
type Message interface {
	// Type is the value of the "type" member.
	Type() string
	// Validate fails when a field breaks the schema or a limit.
	Validate() error
	// members returns every member except "type".
	members() map[string]value
}

// GuestControl is a control message from the guest to the host.
type GuestControl interface {
	Message
	guestControl()
}

// HostControl is a control message from the host to a build VM.
type HostControl interface {
	Message
	hostControl()
}

// Marshal returns a message as canonical JSON (RFC 8785). It validates the
// message first.
func Marshal(m Message) ([]byte, error) {
	if err := m.Validate(); err != nil {
		return nil, err
	}
	members := m.members()
	if members == nil {
		members = map[string]value{}
	}
	members["type"] = stringValue(m.Type())
	return encodeCanonical(objectValue(members))
}

// MarshalFrame returns a message in one frame, as bytes on the wire.
func MarshalFrame(m Message) ([]byte, error) {
	payload, err := Marshal(m)
	if err != nil {
		return nil, err
	}
	return Frame{Type: FrameTypeJSON, Payload: payload}.Encode()
}

// WriteMessage writes a message as one frame with one call to w.
func WriteMessage(w io.Writer, m Message) error {
	b, err := MarshalFrame(m)
	if err != nil {
		return err
	}
	_, err = w.Write(b)
	return err
}

// Messages, guest to host.

// Hello is the guest's first control message after the host connects (spec
// 14.3, amendment B13).
type Hello struct {
	// ProtocolNumber is the guest protocol number (B13): ProtocolNumber.
	ProtocolNumber int64
	// GuestVersion is the aviary-guest version.
	GuestVersion string
	// OS is the guest system, for example PRETTY_NAME of /etc/os-release.
	OS string
	// BootTime is when the guest booted, in microseconds since the epoch, by
	// the guest's clock.
	BootTime int64
	// ImageID is the image id from /etc/aviary/image.json. Information only
	// (spec 14.3). Spec is silent: a guest without that file sends "".
	ImageID string
	// GuestInstanceID is a random id aviary-guest picks each time it
	// starts. Spec is silent: BootTime stays the same when the agent
	// restarts within one boot, so the host needs this id to tell the two
	// runs apart and start the events sequence again (review finding R22-2).
	GuestInstanceID string
	// NextAnswer is the number of the first answer that follows this hello
	// on this connection. Spec is silent: the guest numbers its answers
	// (ready, status, stepResult, manifest) from 1 in each run and keeps
	// each one until a later host message shows the host read it. After a
	// reconnect it sends the kept ones again, starting with this number, and
	// the host drops those it already has (review finding R22-7).
	NextAnswer int64
}

// Ready has no fields. Spec 14.3 lists it but does not say when it is sent.
type Ready struct{}

// Status carries the guest's state. Spec is silent on its fields: one short
// camelCase word.
type Status struct {
	State string
}

// Heartbeat is sent every 2 seconds on the control channel (spec 14.3, 11.4,
// plan ruling Q3).
type Heartbeat struct {
	Sequence int64
	// Time is the guest's clock, in microseconds since the epoch.
	Time int64
}

// StepResult answers provisionStep (spec 14.3, 14.5).
type StepResult struct {
	Index int64
	// ExitCode is -1 for a step ended by a signal or its timeout.
	ExitCode int64
	// DurationMs uses the unit of the manifest's durationMs (spec 8.6).
	DurationMs int64
	// LastEventSequence is the sequence number of the last event the guest
	// sent for this step on the events channel, or 0 when the step wrote no
	// output. Step output and stepResult travel on two channels with no order
	// between them, so the host ends the step only once it has the events up
	// to this number (review finding R22-4).
	// Spec is silent: the field and its name, taken from the events' sequence.
	LastEventSequence int64
}

// ManifestEntry is a name and a version: one installed package or one
// runtime.
type ManifestEntry struct {
	Name    string
	Version string
}

// ManifestPackage is one installed package, as dpkg-query reports it (spec
// 8.6 packages).
type ManifestPackage struct {
	Name    string
	Version string
	// Architecture is the package's architecture, for example arm64 or all.
	Architecture string
}

// SetuidFile is one file with the setuid or setgid bit (spec 8.6 setuid,
// for 7.13).
type SetuidFile struct {
	// Path is the absolute path inside the image.
	Path string
	// Mode is four octal digits, special bits first ("4755"). The first
	// digit has the setuid bit (4), the setgid bit (2) or both.
	Mode string
}

// Manifest answers collectManifest (spec 14.3, 8.6).
type Manifest struct {
	// Packages are the installed packages from dpkg-query, in the order the
	// guest sends them.
	Packages        []ManifestPackage
	RuntimeVersions []ManifestEntry
	// SetuidFiles are the files with the setuid or setgid bit, with their
	// modes.
	SetuidFiles []SetuidFile
}

func (Hello) Type() string      { return "hello" }
func (Ready) Type() string      { return "ready" }
func (Status) Type() string     { return "status" }
func (Heartbeat) Type() string  { return "heartbeat" }
func (StepResult) Type() string { return "stepResult" }
func (Manifest) Type() string   { return "manifest" }

func (Hello) guestControl()      {}
func (Ready) guestControl()      {}
func (Status) guestControl()     {}
func (Heartbeat) guestControl()  {}
func (StepResult) guestControl() {}
func (Manifest) guestControl()   {}

func (m Hello) members() map[string]value {
	return map[string]value{
		"protocolNumber":  intValue(m.ProtocolNumber),
		"guestVersion":    stringValue(m.GuestVersion),
		"os":              stringValue(m.OS),
		"bootTime":        intValue(m.BootTime),
		"imageId":         stringValue(m.ImageID),
		"guestInstanceId": stringValue(m.GuestInstanceID),
		"nextAnswer":      intValue(m.NextAnswer),
	}
}

func (Ready) members() map[string]value { return nil }

func (m Status) members() map[string]value {
	return map[string]value{"state": stringValue(m.State)}
}

func (m Heartbeat) members() map[string]value {
	return map[string]value{"sequence": intValue(m.Sequence), "time": intValue(m.Time)}
}

func (m StepResult) members() map[string]value {
	return map[string]value{
		"index":             intValue(m.Index),
		"exitCode":          intValue(m.ExitCode),
		"durationMs":        intValue(m.DurationMs),
		"lastEventSequence": intValue(m.LastEventSequence),
	}
}

func entriesValue(entries []ManifestEntry) value {
	out := make([]value, 0, len(entries))
	for _, e := range entries {
		out = append(out, objectValue(map[string]value{
			"name":    stringValue(e.Name),
			"version": stringValue(e.Version),
		}))
	}
	return arrayValue(out)
}

func packagesValue(packages []ManifestPackage) value {
	out := make([]value, 0, len(packages))
	for _, p := range packages {
		out = append(out, objectValue(map[string]value{
			"name":         stringValue(p.Name),
			"version":      stringValue(p.Version),
			"architecture": stringValue(p.Architecture),
		}))
	}
	return arrayValue(out)
}

func setuidFilesValue(files []SetuidFile) value {
	out := make([]value, 0, len(files))
	for _, f := range files {
		out = append(out, objectValue(map[string]value{
			"path": stringValue(f.Path),
			"mode": stringValue(f.Mode),
		}))
	}
	return arrayValue(out)
}

func (m Manifest) members() map[string]value {
	return map[string]value{
		"packages":        packagesValue(m.Packages),
		"runtimeVersions": entriesValue(m.RuntimeVersions),
		"setuidFiles":     setuidFilesValue(m.SetuidFiles),
	}
}

func (m Hello) Validate() error {
	c := newCheck(contextGuestControl, m)
	return firstError(
		c.integer(m.ProtocolNumber, "protocolNumber", ProtocolNumberMin, ProtocolNumberMax),
		c.str(m.GuestVersion, "guestVersion", visibleASCII, VersionBytes, false),
		c.str(m.OS, "os", singleLine, OSBytes, false),
		c.integer(m.BootTime, "bootTime", 0, MaxSafeInteger),
		c.str(m.ImageID, "imageId", identifier, IdentifierBytes, true),
		c.str(m.GuestInstanceID, "guestInstanceId", identifier, IdentifierBytes, false),
		c.integer(m.NextAnswer, "nextAnswer", 1, MaxSafeInteger),
	)
}

func (Ready) Validate() error { return nil }

func (m Status) Validate() error {
	return newCheck(contextGuestControl, m).str(m.State, "state", word, StateBytes, false)
}

func (m Heartbeat) Validate() error {
	c := newCheck(contextGuestControl, m)
	return firstError(
		c.integer(m.Sequence, "sequence", 0, MaxSafeInteger),
		c.integer(m.Time, "time", 0, MaxSafeInteger),
	)
}

func (m StepResult) Validate() error {
	c := newCheck(contextGuestControl, m)
	return firstError(
		c.integer(m.Index, "index", StepIndexMin, StepIndexMax),
		c.integer(m.ExitCode, "exitCode", ExitCodeMin, ExitCodeMax),
		c.integer(m.DurationMs, "durationMs", 0, MaxSafeInteger),
		c.integer(m.LastEventSequence, "lastEventSequence", 0, MaxSafeInteger),
	)
}

func (m Manifest) Validate() error {
	c := newCheck(contextGuestControl, m)
	if err := c.count(len(m.Packages), "packages", Packages); err != nil {
		return err
	}
	for _, p := range m.Packages {
		if err := c.pkg(p, "packages"); err != nil {
			return err
		}
	}
	if err := c.count(len(m.RuntimeVersions), "runtimeVersions", RuntimeVersions); err != nil {
		return err
	}
	for _, e := range m.RuntimeVersions {
		if err := c.entry(e, "runtimeVersions"); err != nil {
			return err
		}
	}
	if err := c.count(len(m.SetuidFiles), "setuidFiles", SetuidFiles); err != nil {
		return err
	}
	for _, f := range m.SetuidFiles {
		if err := c.setuidFile(f, "setuidFiles"); err != nil {
			return err
		}
	}
	return nil
}

// Messages, host to guest (build VMs).

// ConfigureBuild is the first message to a build VM (spec 14.3, 14.5).
type ConfigureBuild struct {
	BuildID string
	// CACertificate is the build's CA certificate as PEM. Spec is silent: ""
	// means no CA, which is the M1 case (the build CA comes with M3).
	CACertificate string
	// Environment is set for every step.
	Environment map[string]string
}

// ProvisionStep is one numbered build step (spec 14.3, 8.4 step 5).
type ProvisionStep struct {
	Index int64
	Name  string
	// Script is run by /bin/bash -euo pipefail as root in /root (spec 14.5).
	Script string
	// TimeoutMs is the step's timeout. Spec 8.4 gives a default of 30
	// minutes; the unit is milliseconds, as for durationMs.
	TimeoutMs int64
}

// CollectManifest has no fields.
type CollectManifest struct{}

// CleanImage is the cleanup of spec 8.4 step 7.
type CleanImage struct {
	// ProjectPath is the project's absolute path, which must not exist in
	// the image (plan ruling Q17). Spec is silent: a base build has no
	// project and sends "".
	ProjectPath string
}

// ConfigureSession makes the VM an image session (premium plan E, section
// 1.11): the share is mounted at MountPath as for a run, the CA is installed
// when one is given, and the shell port opens with a root shell. No agent
// starts.
type ConfigureSession struct {
	// MountPath is the project's absolute path, as ConfigureRun.MountPath.
	MountPath string
	// CACertificate is the build CA as PEM; "" means none.
	CACertificate string
	// IdleSeconds is the session's idle limit. The host enforces it; the
	// guest checks its range only. Spec is silent: the guest has no use for it
	// beyond that, it is carried so the host and the guest log the same value.
	IdleSeconds int64
}

// SessionCleaned answers cleanImage in an image session once the project copy
// is unmounted and the cleanup passed (section 1.11). FoundFiles are the
// credential files found, by path only. PrivilegeFault says why the agent
// user has root rights; "" means none.
type SessionCleaned struct {
	FoundFiles     []string
	PrivilegeFault string
}

// Limits of the image session messages. Spec is silent: the numbers of the
// premium plan E, section 1.11 (found files) and 1.9 (two hours idle).
const (
	// SessionFoundFiles is the most paths in SessionCleaned.FoundFiles.
	SessionFoundFiles = 64
	// SessionFoundFileBytes limits one found path.
	SessionFoundFileBytes = 512
	// PrivilegeFaultBytes limits SessionCleaned.PrivilegeFault.
	PrivilegeFaultBytes = 512
	// SessionIdleSecondsMin and SessionIdleSecondsMax bound
	// ConfigureSession.IdleSeconds: one minute to one day.
	SessionIdleSecondsMin int64 = 60
	SessionIdleSecondsMax int64 = 86_400
)

// SessionRefusedMountRoots are refused for a session's mount path on top of
// RefusedMountRoots: the shell user's home.
var SessionRefusedMountRoots = []string{"/root"}

func (ConfigureSession) Type() string { return "configureSession" }
func (SessionCleaned) Type() string   { return "sessionCleaned" }

func (ConfigureSession) hostControl() {}
func (SessionCleaned) guestControl()  {}

func (m ConfigureSession) members() map[string]value {
	return map[string]value{
		"mountPath":     stringValue(m.MountPath),
		"caCertificate": stringValue(m.CACertificate),
		"idleSeconds":   intValue(m.IdleSeconds),
	}
}

func (m SessionCleaned) members() map[string]value {
	return map[string]value{
		"foundFiles":     stringsValue(m.FoundFiles),
		"privilegeFault": stringValue(m.PrivilegeFault),
	}
}

// Validate checks the fields. The mount path has the rule of
// ConfigureRun.MountPath, and it may not overlap RefusedMountRoots nor
// SessionRefusedMountRoots; the guest checks it again before it mounts.
func (m ConfigureSession) Validate() error {
	c := newCheck(contextHostControl, m)
	if err := firstError(
		c.str(m.MountPath, "mountPath", cleanAbsolutePath, PathBytes, false),
		c.str(m.CACertificate, "caCertificate", noNUL, CACertificateBytes, true),
		c.integer(m.IdleSeconds, "idleSeconds", SessionIdleSecondsMin, SessionIdleSecondsMax),
	); err != nil {
		return err
	}
	for _, r := range append(slices.Clone(RefusedMountRoots), SessionRefusedMountRoots...) {
		if Overlaps(m.MountPath, r) {
			return refuse(c.context, `"mountPath" overlaps %s`, r)
		}
	}
	return nil
}

func (m SessionCleaned) Validate() error {
	c := newCheck(contextGuestControl, m)
	if err := c.count(len(m.FoundFiles), "foundFiles", SessionFoundFiles); err != nil {
		return err
	}
	for _, p := range m.FoundFiles {
		if err := c.str(p, "foundFiles", cleanAbsolutePath, SessionFoundFileBytes, false); err != nil {
			return err
		}
	}
	return c.str(m.PrivilegeFault, "privilegeFault", singleLine, PrivilegeFaultBytes, true)
}

// Poweroff has no fields.
type Poweroff struct{}

func (ConfigureBuild) Type() string  { return "configureBuild" }
func (ProvisionStep) Type() string   { return "provisionStep" }
func (CollectManifest) Type() string { return "collectManifest" }
func (CleanImage) Type() string      { return "cleanImage" }
func (Poweroff) Type() string        { return "poweroff" }

func (ConfigureBuild) hostControl()  {}
func (ProvisionStep) hostControl()   {}
func (CollectManifest) hostControl() {}
func (CleanImage) hostControl()      {}
func (Poweroff) hostControl()        {}

func (m ConfigureBuild) members() map[string]value {
	env := make(map[string]value, len(m.Environment))
	for name, v := range m.Environment {
		env[name] = stringValue(v)
	}
	return map[string]value{
		"buildId":       stringValue(m.BuildID),
		"caCertificate": stringValue(m.CACertificate),
		"environment":   objectValue(env),
	}
}

func (m ProvisionStep) members() map[string]value {
	return map[string]value{
		"index":     intValue(m.Index),
		"name":      stringValue(m.Name),
		"script":    stringValue(m.Script),
		"timeoutMs": intValue(m.TimeoutMs),
	}
}

func (CollectManifest) members() map[string]value { return nil }

func (m CleanImage) members() map[string]value {
	return map[string]value{"projectPath": stringValue(m.ProjectPath)}
}

func (Poweroff) members() map[string]value { return nil }

func (m ConfigureBuild) Validate() error {
	c := newCheck(contextHostControl, m)
	if err := firstError(
		c.str(m.BuildID, "buildId", identifier, IdentifierBytes, false),
		c.str(m.CACertificate, "caCertificate", noNUL, CACertificateBytes, true),
		c.count(len(m.Environment), "environment", EnvironmentEntries),
	); err != nil {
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
			c.str(m.Environment[name], "environment", noNUL, EnvironmentValueBytes, true),
		); err != nil {
			return err
		}
	}
	return nil
}

func (m ProvisionStep) Validate() error {
	c := newCheck(contextHostControl, m)
	return firstError(
		c.integer(m.Index, "index", StepIndexMin, StepIndexMax),
		c.str(m.Name, "name", singleLine, StepNameBytes, false),
		c.str(m.Script, "script", noNUL, ScriptBytes, true),
		c.integer(m.TimeoutMs, "timeoutMs", TimeoutMsMin, TimeoutMsMax),
	)
}

func (CollectManifest) Validate() error { return nil }

func (m CleanImage) Validate() error {
	return newCheck(contextHostControl, m).
		str(m.ProjectPath, "projectPath", absolutePath, PathBytes, true)
}

func (Poweroff) Validate() error { return nil }

// Decoding.

// DecodeGuestControl reads one control message from the guest. It fails for
// anything that is not exactly a valid message of that direction.
func DecodeGuestControl(payload []byte) (GuestControl, error) {
	typ, members, err := messageObject(payload, contextGuestControl)
	if err != nil {
		return nil, err
	}
	var m GuestControl
	switch typ {
	case "hello":
		f := newFields(members, typ, "protocolNumber", "guestVersion", "os", "bootTime", "imageId",
			"guestInstanceId", "nextAnswer")
		m = Hello{
			ProtocolNumber:  f.integer("protocolNumber"),
			GuestVersion:    f.string("guestVersion"),
			OS:              f.string("os"),
			BootTime:        f.integer("bootTime"),
			ImageID:         f.string("imageId"),
			GuestInstanceID: f.string("guestInstanceId"),
			NextAnswer:      f.integer("nextAnswer"),
		}
		err = f.err
	case "ready":
		m, err = Ready{}, newFields(members, typ).err
	case "status":
		f := newFields(members, typ, "state")
		m, err = Status{State: f.string("state")}, f.err
	case "heartbeat":
		f := newFields(members, typ, "sequence", "time")
		m, err = Heartbeat{Sequence: f.integer("sequence"), Time: f.integer("time")}, f.err
	case "stepResult":
		f := newFields(members, typ, "index", "exitCode", "durationMs", "lastEventSequence")
		m = StepResult{
			Index:             f.integer("index"),
			ExitCode:          f.integer("exitCode"),
			DurationMs:        f.integer("durationMs"),
			LastEventSequence: f.integer("lastEventSequence"),
		}
		err = f.err
	case "manifest":
		f := newFields(members, typ, "packages", "runtimeVersions", "setuidFiles")
		m = Manifest{
			Packages:        f.packages("packages", Packages),
			RuntimeVersions: f.entries("runtimeVersions", RuntimeVersions),
			SetuidFiles:     f.setuidFiles("setuidFiles", SetuidFiles),
		}
		err = f.err
	case "agentExited":
		f := newFields(members, typ, "code", "signal")
		m, err = AgentExited{Code: f.integer("code"), Signal: f.integer("signal")}, f.err
	case "permissionMode":
		f := newFields(members, typ, "mode")
		m, err = PermissionMode{Mode: f.string("mode")}, f.err
	case "accessRequest":
		keys := []string{"id", "kind", "target", "port", "reason"}
		_, full := members["fullRoot"]
		if full {
			keys = append(keys, "fullRoot")
		}
		f := newFields(members, typ, keys...)
		req := AccessRequest{
			ID:     f.string("id"),
			Kind:   f.string("kind"),
			Target: f.string("target"),
			Port:   f.integer("port"),
			Reason: f.string("reason"),
		}
		if full {
			req.FullRoot = f.boolean("fullRoot")
		}
		m, err = req, f.err
	case "flushed":
		f := newFields(members, typ, "token", "frozen", "synced")
		m = Flushed{Token: f.string("token"), Frozen: f.integer("frozen"), Synced: f.boolean("synced")}
		err = f.err
	case "contextListed":
		m, err = decodeContextListed(members, typ)
	case "contextData":
		m, err = decodeContextData(members, typ)
	case "containers":
		m, err = decodeContainers(members, typ)
	case "containerLog":
		m, err = decodeContainerLog(members, typ)
	case "sessionCleaned":
		f := newFields(members, typ, "foundFiles", "privilegeFault")
		m = SessionCleaned{
			FoundFiles:     f.strings("foundFiles", SessionFoundFiles),
			PrivilegeFault: f.string("privilegeFault"),
		}
		err = f.err
	default:
		return nil, unknownType(typ, contextGuestControl)
	}
	if err != nil {
		return nil, err
	}
	if err := m.Validate(); err != nil {
		return nil, err
	}
	return m, nil
}

// DecodeHostControl reads one control message from the host. It fails for
// anything that is not exactly a valid message of that direction.
func DecodeHostControl(payload []byte) (HostControl, error) {
	typ, members, err := messageObject(payload, contextHostControl)
	if err != nil {
		return nil, err
	}
	var m HostControl
	switch typ {
	case "configureBuild":
		f := newFields(members, typ, "buildId", "caCertificate", "environment")
		m = ConfigureBuild{
			BuildID:       f.string("buildId"),
			CACertificate: f.string("caCertificate"),
			Environment:   f.stringMap("environment", EnvironmentEntries),
		}
		err = f.err
	case "provisionStep":
		f := newFields(members, typ, "index", "name", "script", "timeoutMs")
		m = ProvisionStep{
			Index:     f.integer("index"),
			Name:      f.string("name"),
			Script:    f.string("script"),
			TimeoutMs: f.integer("timeoutMs"),
		}
		err = f.err
	case "collectManifest":
		m, err = CollectManifest{}, newFields(members, typ).err
	case "cleanImage":
		f := newFields(members, typ, "projectPath")
		m, err = CleanImage{ProjectPath: f.string("projectPath")}, f.err
	case "poweroff":
		m, err = Poweroff{}, newFields(members, typ).err
	case "configureSession":
		f := newFields(members, typ, "mountPath", "caCertificate", "idleSeconds")
		m = ConfigureSession{
			MountPath:     f.string("mountPath"),
			CACertificate: f.string("caCertificate"),
			IdleSeconds:   f.integer("idleSeconds"),
		}
		err = f.err
	case "configureRun":
		m, err = decodeConfigureRun(members, typ)
	case "startAgent":
		m, err = decodeStartAgent(members, typ)
	case "signal":
		f := newFields(members, typ, "name")
		m, err = Signal{Name: f.string("name")}, f.err
	case "flush":
		f := newFields(members, typ, "token")
		m, err = Flush{Token: f.string("token")}, f.err
	case "contextList":
		f := newFields(members, typ, "request", "entry")
		m, err = ContextList{Request: f.integer("request"), Entry: f.string("entry")}, f.err
	case "contextRead":
		f := newFields(members, typ, "request", "entry", "index")
		m = ContextRead{Request: f.integer("request"), Entry: f.string("entry"), Index: f.integer("index")}
		err = f.err
	case "restoreState":
		m, err = RestoreState{}, newFields(members, typ).err
	case "collectState":
		m, err = CollectState{}, newFields(members, typ).err
	case "accessAnswer":
		// grant is optional: a host before stage R leaves it out.
		keys := []string{"id", "allowed"}
		if _, ok := members["grant"]; ok {
			keys = append(keys, "grant")
		}
		f := newFields(members, typ, keys...)
		ans := AccessAnswer{ID: f.string("id"), Allowed: f.boolean("allowed")}
		if len(keys) == 3 {
			ans.Grant = f.string("grant")
			if f.err == nil && ans.Grant == "" {
				// Present means one of the grants; only absent means once.
				f.err = refuse(typ, "%q is empty", "grant")
			}
		}
		m, err = ans, f.err
	case "containerWatch":
		f := newFields(members, typ, "on")
		m, err = ContainerWatch{On: f.boolean("on")}, f.err
	case "containerLogWatch":
		f := newFields(members, typ, "id", "on")
		m, err = ContainerLogWatch{ID: f.string("id"), On: f.boolean("on")}, f.err
	case "containerAction":
		f := newFields(members, typ, "id", "action")
		m, err = ContainerAction{ID: f.string("id"), Action: f.string("action")}, f.err
	default:
		return nil, unknownType(typ, contextHostControl)
	}
	if err != nil {
		return nil, err
	}
	if err := m.Validate(); err != nil {
		return nil, err
	}
	return m, nil
}

// DecodeGuestControlFrame is DecodeGuestControl for a frame. A frame of
// another type than FrameTypeJSON is a FrameError.
func DecodeGuestControlFrame(f Frame) (GuestControl, error) {
	payload, err := f.JSONPayload()
	if err != nil {
		return nil, err
	}
	return DecodeGuestControl(payload)
}

// DecodeHostControlFrame is DecodeHostControl for a frame. A frame of
// another type than FrameTypeJSON is a FrameError.
func DecodeHostControlFrame(f Frame) (HostControl, error) {
	payload, err := f.JSONPayload()
	if err != nil {
		return nil, err
	}
	return DecodeHostControl(payload)
}

// messageObject returns the "type" and the other members of one message.
func messageObject(payload []byte, context string) (string, map[string]value, error) {
	v, err := parseMessage(payload, context)
	if err != nil {
		return "", nil, err
	}
	if v.kind != kindObject {
		return "", nil, refuse(context, "the message is %s, not an object", v.kind)
	}
	t, ok := v.obj["type"]
	if !ok {
		return "", nil, refuse(context, `the message has no "type"`)
	}
	if t.kind != kindString {
		return "", nil, refuse(context, `"type" is %s, not a string`, t.kind)
	}
	delete(v.obj, "type")
	return t.s, v.obj, nil
}

func unknownType(typ, context string) error {
	return refuse(context, "unknown message type %s", quoted(typ))
}

// fields reads the members of one message with the exact set of names it
// must have. The first error is kept in err; later reads return zero
// values.
type fields struct {
	m       map[string]value
	context string
	err     error
}

func newFields(members map[string]value, context string, keys ...string) *fields {
	f := &fields{m: members, context: context}
	names := make([]string, 0, len(members))
	for name := range members {
		names = append(names, name)
	}
	slices.Sort(names)
	for _, name := range names {
		if !slices.Contains(keys, name) {
			f.err = refuse(context, "unknown field %s", quoted(name))
			return f
		}
	}
	sorted := slices.Sorted(slices.Values(keys))
	for _, key := range sorted {
		if _, ok := members[key]; !ok {
			f.err = refuse(context, "missing field %q", key)
			return f
		}
	}
	return f
}

func (f *fields) wrongKind(key string, v value, expected string) {
	if f.err == nil {
		f.err = refuse(f.context, "%q is %s, not %s", key, v.kind, expected)
	}
}

func (f *fields) get(key string, kind valueKind, expected string) (value, bool) {
	if f.err != nil {
		return value{}, false
	}
	v := f.m[key]
	if v.kind != kind {
		f.wrongKind(key, v, expected)
		return value{}, false
	}
	return v, true
}

func (f *fields) string(key string) string {
	v, _ := f.get(key, kindString, "a string")
	return v.s
}

func (f *fields) integer(key string) int64 {
	v, _ := f.get(key, kindInteger, "a number")
	return v.n
}

func (f *fields) array(key string, limit int) []value {
	v, ok := f.get(key, kindArray, "a list")
	if !ok {
		return nil
	}
	if len(v.arr) > limit {
		f.err = refuse(f.context, "%q has more than %d entries", key, limit)
		return nil
	}
	return v.arr
}

// objects reads the objects of a list, calling read with the fields of each,
// read with the exact set of names it must have. It stops at the first error.
func (f *fields) objects(key string, limit int, keys []string, read func(g *fields)) {
	elements := f.array(key, limit)
	if f.err != nil {
		return
	}
	for _, e := range elements {
		if e.kind != kindObject {
			f.wrongKind(key, e, "a list of objects")
			return
		}
		g := newFields(e.obj, f.context+" "+key, keys...)
		read(g)
		if g.err != nil {
			f.err = g.err
			return
		}
	}
}

func (f *fields) entries(key string, limit int) []ManifestEntry {
	out := []ManifestEntry{}
	f.objects(key, limit, []string{"name", "version"}, func(g *fields) {
		out = append(out, ManifestEntry{Name: g.string("name"), Version: g.string("version")})
	})
	if f.err != nil {
		return nil
	}
	return out
}

func (f *fields) packages(key string, limit int) []ManifestPackage {
	out := []ManifestPackage{}
	f.objects(key, limit, []string{"name", "version", "architecture"}, func(g *fields) {
		out = append(out, ManifestPackage{
			Name:         g.string("name"),
			Version:      g.string("version"),
			Architecture: g.string("architecture"),
		})
	})
	if f.err != nil {
		return nil
	}
	return out
}

func (f *fields) setuidFiles(key string, limit int) []SetuidFile {
	out := []SetuidFile{}
	f.objects(key, limit, []string{"path", "mode"}, func(g *fields) {
		out = append(out, SetuidFile{Path: g.string("path"), Mode: g.string("mode")})
	})
	if f.err != nil {
		return nil
	}
	return out
}

func (f *fields) stringMap(key string, limit int) map[string]string {
	v, ok := f.get(key, kindObject, "an object")
	if !ok {
		return nil
	}
	if len(v.obj) > limit {
		f.err = refuse(f.context, "%q has more than %d entries", key, limit)
		return nil
	}
	out := make(map[string]string, len(v.obj))
	for name, member := range v.obj {
		if member.kind != kindString {
			f.wrongKind(key, member, "an object of strings")
			return nil
		}
		out[name] = member.s
	}
	return out
}

// Checks every message runs before it is encoded and after it is decoded.

// charClass says what a string may contain.
type charClass int

const (
	// identifier: ASCII letters, digits, '_', '.' and '-'.
	identifier charClass = iota
	// word: an ASCII letter, then ASCII letters and digits.
	word
	// visibleASCII: printable ASCII without the space (0x21 to 0x7E).
	visibleASCII
	// singleLine: any character except the C0 and C1 controls and DEL.
	singleLine
	// multiLine: as singleLine, and also the tab, the line feed and the carriage
	// return. Each takes two bytes in JSON.
	multiLine
	// noNUL: any character except U+0000.
	noNUL
	// environmentName: an ASCII letter or '_', then ASCII letters, digits
	// and '_'.
	environmentName
	// absolutePath: starts with '/'; no U+0000.
	absolutePath
	// cleanAbsolutePath: starts with '/', then one or more components; no
	// empty, "." or ".." component, no C0, C1 or DEL control and no trailing
	// '/'. The root alone is refused.
	cleanAbsolutePath
	// cleanRelativePath: like cleanAbsolutePath without the leading '/'.
	cleanRelativePath
	// userName: a lowercase letter or '_', then lowercase letters, digits, '_'
	// and '-'.
	userName
	// contextID: lowercase ASCII letters, digits and '-' (ruling S6).
	contextID
)

type check struct {
	context string
}

func newCheck(direction string, m Message) check {
	return check{context: direction + ", " + m.Type()}
}

func firstError(errs ...error) error {
	for _, err := range errs {
		if err != nil {
			return err
		}
	}
	return nil
}

func (c check) integer(v int64, field string, lo, hi int64) error {
	if v < lo || v > hi {
		return refuse(c.context, "%q is %d, outside %d to %d", field, v, lo, hi)
	}
	return nil
}

func (c check) count(n int, field string, limit int) error {
	if n > limit {
		return refuse(c.context, "%q has more than %d entries", field, limit)
	}
	return nil
}

func (c check) entry(e ManifestEntry, field string) error {
	return firstError(
		c.str(e.Name, field, singleLine, ManifestFieldBytes, false),
		c.str(e.Version, field, singleLine, ManifestFieldBytes, false),
	)
}

// pkg checks one package. Spec is silent: dpkg architectures are words such
// as arm64 and all, so the identifier characters are enough.
func (c check) pkg(p ManifestPackage, field string) error {
	return firstError(
		c.str(p.Name, field, singleLine, ManifestFieldBytes, false),
		c.str(p.Version, field, singleLine, ManifestFieldBytes, false),
		c.str(p.Architecture, field, identifier, ArchitectureBytes, false),
	)
}

// setuidFile checks one setuid entry: an absolute path and a mode of four
// octal digits whose first digit has the setuid or the setgid bit.
func (c check) setuidFile(f SetuidFile, field string) error {
	if err := c.str(f.Path, field, absolutePath, SetuidPathBytes, false); err != nil {
		return err
	}
	if !ValidSetuidMode(f.Mode) {
		return refuse(c.context, "%q has a mode that is not %d octal digits with the setuid or setgid bit",
			field, SetuidModeDigits)
	}
	return nil
}

// ValidSetuidMode reports whether mode is SetuidModeDigits octal digits
// whose first digit has the setuid bit (4), the setgid bit (2) or both.
func ValidSetuidMode(mode string) bool {
	if len(mode) != SetuidModeDigits {
		return false
	}
	for i := 0; i < len(mode); i++ {
		if mode[i] < '0' || mode[i] > '7' {
			return false
		}
	}
	return (mode[0]-'0')&6 != 0
}

// str checks one string. A string that is not valid UTF-8 is refused too: a
// Swift string cannot hold one, and a decoded string never is one, so this
// matters only for a message built in Go.
func (c check) str(v, field string, class charClass, maxBytes int, allowEmpty bool) error {
	if !utf8.ValidString(v) {
		return refuse(c.context, "%q is not valid UTF-8", field)
	}
	if len(v) == 0 {
		if !allowEmpty {
			return refuse(c.context, "%q is empty", field)
		}
		return nil
	}
	if len(v) > maxBytes {
		return refuse(c.context, "%q is %d bytes, more than %d", field, len(v), maxBytes)
	}
	if !allowed(v, class) {
		return refuse(c.context, "%q holds a character it may not hold", field)
	}
	return nil
}

func isLetter(r rune) bool { return ('a' <= r && r <= 'z') || ('A' <= r && r <= 'Z') }
func isDigit(r rune) bool  { return '0' <= r && r <= '9' }

func allRunes(s string, ok func(rune) bool) bool {
	for _, r := range s {
		if !ok(r) {
			return false
		}
	}
	return true
}

// allowed is called with a non-empty, valid UTF-8 string.
func allowed(s string, class charClass) bool {
	first, _ := utf8.DecodeRuneInString(s)
	switch class {
	case identifier:
		return allRunes(s, func(r rune) bool {
			return isLetter(r) || isDigit(r) || r == '_' || r == '.' || r == '-'
		})
	case word:
		return isLetter(first) && allRunes(s, func(r rune) bool { return isLetter(r) || isDigit(r) })
	case visibleASCII:
		return allRunes(s, func(r rune) bool { return 0x21 <= r && r <= 0x7E })
	case singleLine:
		return allRunes(s, func(r rune) bool { return r > 0x1F && (r < 0x7F || r > 0x9F) })
	case multiLine:
		return allRunes(s, func(r rune) bool {
			return r == '\t' || r == '\n' || r == '\r' || (r > 0x1F && (r < 0x7F || r > 0x9F))
		})
	case noNUL:
		return allRunes(s, func(r rune) bool { return r != 0 })
	case environmentName:
		return (isLetter(first) || first == '_') &&
			allRunes(s, func(r rune) bool { return isLetter(r) || isDigit(r) || r == '_' })
	case absolutePath:
		return first == '/' && allRunes(s, func(r rune) bool { return r != 0 })
	case cleanAbsolutePath:
		return first == '/' && cleanComponents(s[1:])
	case cleanRelativePath:
		return first != '/' && cleanComponents(s)
	case userName:
		isLower := func(r rune) bool { return 'a' <= r && r <= 'z' }
		return (isLower(first) || first == '_') &&
			allRunes(s, func(r rune) bool { return isLower(r) || isDigit(r) || r == '_' || r == '-' })
	case contextID:
		return allRunes(s, func(r rune) bool { return ('a' <= r && r <= 'z') || isDigit(r) || r == '-' })
	}
	return false
}

// cleanComponents reports whether s is components joined by '/', none empty,
// "." or "..", with no control character.
func cleanComponents(s string) bool {
	if !allRunes(s, func(r rune) bool { return r > 0x1F && (r < 0x7F || r > 0x9F) }) {
		return false
	}
	for _, part := range strings.Split(s, "/") {
		if part == "" || part == "." || part == ".." {
			return false
		}
	}
	return true
}

// The access requests of aviary-request (next version plan, task C5; guest
// protocol 9). The command aviary-request, run by the agent, writes one line
// to the access socket; the guest agent checks it, sends accessRequest to the
// host and waits for accessAnswer with the same id. The guest never decides:
// what the line asks for is a claim of the agent's process, and the host
// checks it again (rules R-C1 to R-C3).

// AccessKinds are the kinds an access request may have.
var AccessKinds = []string{"host", "port", "folder", AccessKindRoot, AccessKindPath}

// AccessKindPath asks to write to a protected path of a Direct mount run
// (shared folder plan, sections 3 and 4; guest protocol 11). Its target is
// the path relative to the project root, a clean relative path of at most
// AccessTargetBytes, and it has no port.
const AccessKindPath = "path"

// Root on request (next version plan, stage R).
const (
	// AccessKindRoot asks for root in the run's VM. Its target is always
	// AccessTargetRoot and it has no port.
	AccessKindRoot = "root"
	// AccessTargetRoot is the one target of AccessKindRoot.
	AccessTargetRoot = "root"
	// AccessKindRootRelease is a line of the access socket only, never a
	// frame: the sudo front gives back a grant of AccessGrantOnce when its
	// command ends. Its target is AccessTargetRoot.
	AccessKindRootRelease = "root-release"
	// AccessGrantOnce and AccessGrantSession are the grants an allowed
	// AccessAnswer may carry. A missing grant counts as AccessGrantOnce.
	AccessGrantOnce    = "once"
	AccessGrantSession = "session"
)

// IsAccessKind reports whether s is one of AccessKinds.
func IsAccessKind(s string) bool { return slices.Contains(AccessKinds, s) }

const contextAccessLine = "access socket, agent to guest"

// AccessRequest goes from the guest to the host: the agent asks for access.
type AccessRequest struct {
	// ID is made by the guest: an identifier of at most IdentifierBytes,
	// echoed in AccessAnswer.
	ID string
	// Kind is one of AccessKinds.
	Kind string
	// Target is what is asked for: one line, at most AccessTargetBytes.
	Target string
	// Port is 0 to AccessPortMax; 0 means none. Spec is silent: a missing
	// port is sent as 0, so every field is required as in every message.
	Port int64
	// Reason is the agent's text, cleaned by CleanAccessReason; may be empty.
	Reason string
	// FullRoot is set only for AccessKindRoot (stage R re-review, R-S1): the
	// command runs a shell or interpreter, or names a path the agent's user
	// can change, so allowing it even once gives the agent full root. It is
	// an optional member, sent only when true.
	FullRoot bool
}

// AccessAnswer goes from the host to the guest: the answer to the
// AccessRequest with ID.
type AccessAnswer struct {
	ID      string
	Allowed bool
	// Grant is AccessGrantOnce, AccessGrantSession or empty (once). The
	// guest reads it only for an allowed request of AccessKindRoot.
	Grant string
}

func (AccessRequest) Type() string  { return "accessRequest" }
func (AccessRequest) guestControl() {}
func (AccessAnswer) Type() string   { return "accessAnswer" }
func (AccessAnswer) hostControl()   {}

func (m AccessRequest) members() map[string]value {
	v := map[string]value{
		"id":     stringValue(m.ID),
		"kind":   stringValue(m.Kind),
		"target": stringValue(m.Target),
		"port":   intValue(m.Port),
		"reason": stringValue(m.Reason),
	}
	if m.FullRoot {
		v["fullRoot"] = value{kind: kindBool, b: true}
	}
	return v
}

func (m AccessAnswer) members() map[string]value {
	v := map[string]value{
		"id":      stringValue(m.ID),
		"allowed": {kind: kindBool, b: m.Allowed},
	}
	if m.Grant != "" {
		v["grant"] = stringValue(m.Grant)
	}
	return v
}

// Validate refuses an unknown kind, a target that is empty, too long or holds
// a control character (a NUL or a line break among them), a port out of
// range and a reason that is not clean.
func (m AccessRequest) Validate() error {
	c := newCheck(contextGuestControl, m)
	return firstError(
		c.str(m.ID, "id", identifier, IdentifierBytes, false),
		c.choice(m.Kind, "kind", AccessKinds...),
		c.str(m.Target, "target", singleLine, AccessTargetBytes, false),
		c.integer(m.Port, "port", 0, AccessPortMax),
		c.str(m.Reason, "reason", singleLine, AccessReasonBytes, true),
		c.rootTarget(m.Kind, m.Target, m.Port),
		c.pathTarget(m.Kind, m.Target, m.Port, true),
		c.fullRoot(m.Kind, m.FullRoot),
	)
}

// fullRoot refuses FullRoot on a request that is not for root.
func (c check) fullRoot(kind string, full bool) error {
	if full && kind != AccessKindRoot {
		return refuse(c.context, "a %s request has no %q", kind, "fullRoot")
	}
	return nil
}

// rootTarget refuses a request for root whose target is not AccessTargetRoot
// or that names a port.
func (c check) rootTarget(kind, target string, port int64) error {
	if kind != AccessKindRoot && kind != AccessKindRootRelease {
		return nil
	}
	if err := c.literal(target, "target", AccessTargetRoot); err != nil {
		return err
	}
	if port != 0 {
		return refuse(c.context, "a %s request has no port", kind)
	}
	return nil
}

// pathTarget refuses a request of AccessKindPath whose target is not a clean
// relative path (no leading '/', no empty, "." or ".." component, no
// control), or, in the frame to the host (allowAbsolute), a clean absolute path (a
// Desktop working folder, desktop SSH plan 9.4), or that names a port.
func (c check) pathTarget(kind, target string, port int64, allowAbsolute bool) error {
	if kind != AccessKindPath {
		return nil
	}
	class := cleanRelativePath
	if allowAbsolute && strings.HasPrefix(target, "/") {
		// Desktop SSH plan 9.4: a Desktop working folder is asked for by its
		// absolute guest path, in the guest's request to the host. The
		// agent's own access line still names a relative path only.
		class = cleanAbsolutePath
	}
	if err := c.str(target, "target", class, AccessTargetBytes, false); err != nil {
		return err
	}
	if port != 0 {
		return refuse(c.context, "a %s request has no port", kind)
	}
	return nil
}

// Validate refuses an id that is not an identifier and an unknown grant.
func (m AccessAnswer) Validate() error {
	c := newCheck(contextHostControl, m)
	if err := c.str(m.ID, "id", identifier, IdentifierBytes, false); err != nil {
		return err
	}
	if m.Grant == "" {
		return nil
	}
	return c.choice(m.Grant, "grant", AccessGrantOnce, AccessGrantSession)
}

// AccessLine is the one line a client writes to the access socket:
// {"kind":"host","target":"example.com","port":443,"reason":"why"}. kind and
// target are required; port and reason may be left out.
type AccessLine struct {
	Kind   string
	Target string
	Port   int64
	Reason string
	// Argv is the command of a request of AccessKindRoot (required) or
	// AccessKindRootRelease (optional), as a list, so argument borders are
	// kept. The guest renders the text shown to the person from it.
	Argv []string
}

// AccessArgvEntries bounds argv in an access line.
const AccessArgvEntries = 64

// AccessReasonCutMark ends a reason that CleanAccessReason had to cut, so the
// person sees that the text is not whole.
const AccessReasonCutMark = " (cut)"

// DecodeAccessLine reads one line of the access socket with the strict
// reader of the protocol: one JSON object, no unknown or duplicate member, a
// known kind, a clean target and a port in range. The reason is cleaned with
// CleanAccessReason, never refused. The line comes from any process of the
// agent's user, so it is untrusted.
func DecodeAccessLine(line []byte) (AccessLine, error) {
	if len(line) > AccessInputBytes {
		return AccessLine{}, refuse(contextAccessLine, "the line is more than %d bytes", AccessInputBytes)
	}
	v, err := parseMessage(line, contextAccessLine)
	if err != nil {
		return AccessLine{}, err
	}
	if v.kind != kindObject {
		return AccessLine{}, refuse(contextAccessLine, "the line is %s, not an object", v.kind)
	}
	keys := []string{"kind", "target"}
	for _, optional := range []string{"port", "reason", "argv"} {
		if _, ok := v.obj[optional]; ok {
			keys = append(keys, optional)
		}
	}
	f := newFields(v.obj, contextAccessLine, keys...)
	a := AccessLine{Kind: f.string("kind"), Target: f.string("target")}
	if slices.Contains(keys, "port") {
		a.Port = f.integer("port")
	}
	if slices.Contains(keys, "reason") {
		a.Reason = CleanAccessReason(f.string("reason"))
	}
	if slices.Contains(keys, "argv") {
		a.Argv = []string{}
		for _, e := range f.array("argv", AccessArgvEntries) {
			if e.kind != kindString {
				return AccessLine{}, refuse(contextAccessLine, "%q holds %s, not a string", "argv", e.kind)
			}
			a.Argv = append(a.Argv, e.s)
		}
	}
	if f.err != nil {
		return AccessLine{}, f.err
	}
	// Stage R: a request for root names its command as a list; no other
	// kind has one.
	switch {
	case a.Kind == AccessKindRoot && len(a.Argv) == 0:
		return AccessLine{}, refuse(contextAccessLine, "a %s request needs %q", a.Kind, "argv")
	case a.Kind != AccessKindRoot && a.Kind != AccessKindRootRelease && a.Argv != nil:
		return AccessLine{}, refuse(contextAccessLine, "a %s request has no %q", a.Kind, "argv")
	}
	c := check{context: contextAccessLine}
	if err := firstError(
		c.choice(a.Kind, "kind", append(slices.Clone(AccessKinds), AccessKindRootRelease)...),
		c.str(a.Target, "target", singleLine, AccessTargetBytes, false),
		c.integer(a.Port, "port", 0, AccessPortMax),
		c.rootTarget(a.Kind, a.Target, a.Port),
		c.pathTarget(a.Kind, a.Target, a.Port, false),
	); err != nil {
		return AccessLine{}, err
	}
	return a, nil
}

// CleanAccessReason applies rule R-C2: every control character and line
// break (C0, C1, DEL, U+2028, U+2029) becomes a space, a format character
// (bidi controls, zero-width characters) becomes a visible escape such as
// \u{202E}, so the text cannot be shown in another order than its bytes, and
// an invalid byte becomes U+FFFD. A text longer than AccessReasonBytes is cut,
// without splitting a character or an escape, and ends with
// AccessReasonCutMark; the result is at most AccessReasonBytes.
func CleanAccessReason(s string) string { return cleanText(s, AccessReasonBytes) }

// cleanText is CleanAccessReason with a bound of limit bytes.
func cleanText(s string, limit int) string {
	var pieces []string
	total := 0
	for _, r := range s {
		var p string
		switch {
		case r < 0x20 || (r >= 0x7F && r <= 0x9F) || r == 0x2028 || r == 0x2029:
			p = " "
		case unicode.Is(unicode.Cf, r):
			p = fmt.Sprintf("\\u{%X}", r)
		default:
			p = string(r) // an invalid byte is utf8.RuneError here
		}
		pieces = append(pieces, p)
		total += len(p)
	}
	if total <= limit {
		return strings.Join(pieces, "")
	}
	var b strings.Builder
	for _, p := range pieces {
		if b.Len()+len(p) > limit-len(AccessReasonCutMark) {
			break
		}
		b.WriteString(p)
	}
	return b.String() + AccessReasonCutMark
}

// The containers of the run's VM (next version plan, task K4; guest protocol
// 10). The guest reads the agent's rootless Podman and sends what it finds
// while the host watches. Every field comes from the agent's Podman, so it is
// untrusted: the guest cleans each text with CleanContainerText and drops a
// row whose id is not a container id; the host checks the same bounds again.

// ContainerStates are the states a container row may have.
var ContainerStates = []string{"running", "exited", "created"}

// ContainerActions are the actions containerAction may ask for.
var ContainerActions = []string{"start", "stop", "restart", "remove"}

// CleanContainerText cleans one text of a container row as CleanAccessReason
// does, cut to ContainerTextBytes.
func CleanContainerText(s string) string { return cleanText(s, ContainerTextBytes) }

// IsContainerID reports whether s is ContainerIDMinBytes to
// ContainerIDMaxBytes lowercase hexadecimal digits. Only such an id goes into
// a frame or a Podman path, so it can hold no '/', '.' or '?'.
func IsContainerID(s string) bool {
	if len(s) < ContainerIDMinBytes || len(s) > ContainerIDMaxBytes {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}

// ContainerRow is one container of the agent's Podman.
type ContainerRow struct {
	// ID is a container id (IsContainerID).
	ID string
	// Name, Image, Ports and Project are cleaned texts of at most
	// ContainerTextBytes; each may be empty. Ports reads like
	// "127.0.0.1:8080->80/tcp, 5432/tcp"; Project is the Compose project.
	Name    string
	Image   string
	Ports   string
	Project string
	// State is one of ContainerStates.
	State string
	// ExitCode is ContainerExitCodeMin to ContainerExitCodeMax.
	ExitCode int64
	// StartedAt is the start time in Unix seconds; 0 means never started.
	StartedAt int64
}

// Containers goes from the guest to the host: the containers of the agent's
// Podman, at most ContainerRows.
type Containers struct {
	Rows []ContainerRow
}

// ContainerLog goes from the guest to the host: a chunk of one container's
// log, bytes as Podman gave them.
type ContainerLog struct {
	ID string
	// Sequence counts the chunks of one log watch from 0.
	Sequence int64
	// Data is 1 to ContainerLogBytes bytes; on the wire canonical base64.
	Data []byte
}

// ContainerWatch goes from the host to the guest: send containers every two
// seconds (On) or stop.
type ContainerWatch struct {
	On bool
}

// ContainerLogWatch goes from the host to the guest: follow the log of the
// container ID (On) or stop.
type ContainerLogWatch struct {
	ID string
	On bool
}

// ContainerAction goes from the host to the guest: one of ContainerActions on
// the container ID. The guest acts only on an id of the last list it sent.
type ContainerAction struct {
	ID     string
	Action string
}

func (Containers) Type() string        { return "containers" }
func (Containers) guestControl()       {}
func (ContainerLog) Type() string      { return "containerLog" }
func (ContainerLog) guestControl()     {}
func (ContainerWatch) Type() string    { return "containerWatch" }
func (ContainerWatch) hostControl()    {}
func (ContainerLogWatch) Type() string { return "containerLogWatch" }
func (ContainerLogWatch) hostControl() {}
func (ContainerAction) Type() string   { return "containerAction" }
func (ContainerAction) hostControl()   {}

func (m Containers) members() map[string]value {
	rows := make([]value, 0, len(m.Rows))
	for _, r := range m.Rows {
		rows = append(rows, objectValue(map[string]value{
			"id":        stringValue(r.ID),
			"name":      stringValue(r.Name),
			"image":     stringValue(r.Image),
			"ports":     stringValue(r.Ports),
			"project":   stringValue(r.Project),
			"state":     stringValue(r.State),
			"exitCode":  intValue(r.ExitCode),
			"startedAt": intValue(r.StartedAt),
		}))
	}
	return map[string]value{"containers": arrayValue(rows)}
}

func (m ContainerLog) members() map[string]value {
	return map[string]value{
		"id":       stringValue(m.ID),
		"sequence": intValue(m.Sequence),
		"data":     stringValue(base64.StdEncoding.EncodeToString(m.Data)),
	}
}

func (m ContainerWatch) members() map[string]value {
	return map[string]value{"on": {kind: kindBool, b: m.On}}
}

func (m ContainerLogWatch) members() map[string]value {
	return map[string]value{"id": stringValue(m.ID), "on": {kind: kindBool, b: m.On}}
}

func (m ContainerAction) members() map[string]value {
	return map[string]value{"id": stringValue(m.ID), "action": stringValue(m.Action)}
}

// containerID refuses a text that is not a container id.
func (c check) containerID(id, field string) error {
	if !IsContainerID(id) {
		return refuse(c.context, "%q is not %d to %d lowercase hexadecimal digits",
			field, ContainerIDMinBytes, ContainerIDMaxBytes)
	}
	return nil
}

// Validate refuses more than ContainerRows rows, an id that is not a
// container id or is in two rows, an unknown state, a text over ContainerTextBytes or with a
// control character, and numbers out of range.
func (m Containers) Validate() error {
	c := newCheck(contextGuestControl, m)
	if err := c.count(len(m.Rows), "containers", ContainerRows); err != nil {
		return err
	}
	seen := make(map[string]bool, len(m.Rows))
	for _, r := range m.Rows {
		// Review N-1: an id names one row; the host keys its list by it.
		if seen[r.ID] {
			return refuse(c.context, "the id %s is in more than one row", r.ID)
		}
		seen[r.ID] = true
		if err := firstError(
			c.containerID(r.ID, "id"),
			c.str(r.Name, "name", singleLine, ContainerTextBytes, true),
			c.str(r.Image, "image", singleLine, ContainerTextBytes, true),
			c.str(r.Ports, "ports", singleLine, ContainerTextBytes, true),
			c.str(r.Project, "project", singleLine, ContainerTextBytes, true),
			c.choice(r.State, "state", ContainerStates...),
			c.integer(r.ExitCode, "exitCode", ContainerExitCodeMin, ContainerExitCodeMax),
			c.integer(r.StartedAt, "startedAt", 0, MaxSafeInteger),
		); err != nil {
			return err
		}
	}
	return nil
}

// Validate refuses an id that is not a container id, a sequence out of range
// and data that is empty or over ContainerLogBytes.
func (m ContainerLog) Validate() error {
	c := newCheck(contextGuestControl, m)
	if err := firstError(
		c.containerID(m.ID, "id"),
		c.integer(m.Sequence, "sequence", 0, MaxSafeInteger),
	); err != nil {
		return err
	}
	if len(m.Data) == 0 {
		return refuse(c.context, `"data" is empty`)
	}
	if len(m.Data) > ContainerLogBytes {
		return refuse(c.context, `"data" is more than %d bytes`, ContainerLogBytes)
	}
	return nil
}

func (ContainerWatch) Validate() error { return nil }

// Validate refuses an id that is not a container id.
func (m ContainerLogWatch) Validate() error {
	return newCheck(contextHostControl, m).containerID(m.ID, "id")
}

// Validate refuses an id that is not a container id and an unknown action.
func (m ContainerAction) Validate() error {
	c := newCheck(contextHostControl, m)
	return firstError(
		c.containerID(m.ID, "id"),
		c.choice(m.Action, "action", ContainerActions...),
	)
}

func decodeContainers(members map[string]value, typ string) (Containers, error) {
	f := newFields(members, typ, "containers")
	rows := []ContainerRow{}
	f.objects("containers", ContainerRows,
		[]string{"id", "name", "image", "ports", "project", "state", "exitCode", "startedAt"},
		func(g *fields) {
			rows = append(rows, ContainerRow{
				ID:        g.string("id"),
				Name:      g.string("name"),
				Image:     g.string("image"),
				Ports:     g.string("ports"),
				Project:   g.string("project"),
				State:     g.string("state"),
				ExitCode:  g.integer("exitCode"),
				StartedAt: g.integer("startedAt"),
			})
		})
	if f.err != nil {
		return Containers{}, f.err
	}
	return Containers{Rows: rows}, nil
}

func decodeContainerLog(members map[string]value, typ string) (ContainerLog, error) {
	f := newFields(members, typ, "id", "sequence", "data")
	m := ContainerLog{ID: f.string("id"), Sequence: f.integer("sequence")}
	m.Data = f.base64Limit("data", ContainerLogBytes)
	return m, f.err
}
