package proto

// The vsock ports of the guest channels (amendment A1, plan ruling Q3).
//
// Spec 14.3 has the guest connect to the host on ports 1024 to 1027.
// Amendment A1 turns this round: aviary-guest listens on ports below 1024,
// which only root can bind in the guest, and aviaryd connects in. The guest
// serves one host connection per channel at a time.
const (
	// PortControl carries JSON control messages, both ways. The heartbeat
	// is a control message.
	PortControl uint32 = 1020
	// PortTerminal carries binary terminal frames, both ways (run VMs, M2).
	PortTerminal uint32 = 1021
	// PortEvents carries build step output from the guest and the host's
	// acknowledgements.
	PortEvents uint32 = 1022
	// PortBulk carries files, both ways.
	PortBulk uint32 = 1023
	// PortShell carries shell terminals, one shell a connection (plan
	// ruling J1 of M5 wave 10). Its frames are those of PortTerminal. It is
	// below 1024 like the others, so only root can bind it (A1).
	PortShell uint32 = 1019
	// PortForward carries forwarded TCP connections, one connection a
	// forwarded connection (ruling M1 of M5 wave 13). Its framing is in
	// forward.go. Below 1024 like the others (A1).
	PortForward uint32 = 1018
	// PortSSH carries SSH, one SSH connection a vsock connection: the guest
	// joins it to a sshd started for that connection only (desktop SSH plan,
	// D1). Below 1024 like the others (A1).
	PortSSH uint32 = 1017

	// FirstUnprivilegedPort is the first port an unprivileged guest process
	// may bind. Every guest port is below it.
	FirstUnprivilegedPort uint32 = 1024
)

// ProtocolNumber is the guest protocol number this build speaks (amendment
// B13). The guest sends it in hello. Raise it on any change of a message or
// a frame rule once a guest has shipped. The host accepts the current number
// and the previous one. Protocol 2 adds flush and flushed (M4, plan ruling
// H29). Protocol 3 adds the shell terminals of PortShell (plan ruling J1 of
// M5 wave 10). Protocol 4 adds the further folders, volumes in configureRun
// (ruling L5 of M5 wave 12); the field is sent only when the list is not empty.
// Protocol 5 adds port forwarding: PortForward and forwardPorts in
// configureRun (ruling M1 of M5 wave 13); the field is sent only when the list
// is not empty. Protocol 6 adds systemFiles and contextFiles in configureRun
// and the messages contextList, contextRead, contextListed and contextData
// (rulings S1, S6, S7 of the context plan); both fields are sent only when the
// list is not empty. Protocol 7 adds the image session: configureSession,
// and sessionCleaned as the answer to cleanImage in a session (premium plan
// E, section 1.11). Protocol 8 adds permissionMode, the agent's permission mode
// as a hook reported it (first test fixes plan, point 8, task P2). Protocol 9
// adds accessRequest and accessAnswer: the agent asks the person for access
// with aviary-request (next version plan, task C5). Protocol 10 adds the
// containers of the run's VM: containers and containerLog from the guest,
// containerWatch, containerLogWatch and containerAction from the host (next
// version plan, task K4). The guest sends container frames only while the
// host watches, so a host older than 10, which never sends containerWatch,
// gets none. Protocol 11 adds Direct mount: filesystemMode "direct" and
// protectedPaths in configureRun, and the access kind "path" (shared folder
// plan, W1). The host sends a direct run only to a guest of protocol 11 or
// newer. Protocol 12 adds the SSH gate: PortSSH and ssh in configureRun
// (desktop SSH plan, D1). The host sends ssh only to a guest of protocol 12 or
// newer.
const ProtocolNumber = 12

// Length and range limits of the guest protocol (spec 7.7: strict schema).
//
// Spec is silent: every number here. They are the numbers of the Swift side
// (GuestLimits in AviaryKit) and are mirrored in
// tests/fixtures/vsock/limits.json, which the Swift and Go tests both check.
// String lengths count UTF-8 bytes.
//
// Every message that passes these limits fits in one frame (spec 14.3: at
// most 1 MiB) with MessageRoom to spare (review finding R22-1). The worst
// case counts the JSON escapes: a control character takes 6 bytes (\u0001)
// and '"' or '\' takes 2. The largest messages, worst case: manifest about
// 862 KB, configureBuild about 893 KB, provisionStep about 787 KB. A real
// machine can go beyond them, for example with more than Packages packages;
// the guest then answers collectManifest with status manifestFailed at once.
const (
	// MessageRoom is the least number of bytes every valid message leaves
	// free in its frame.
	MessageRoom = 64 * 1024

	// MaxSafeInteger is the largest integer JSON carries exactly in an IEEE
	// 754 double (2^53 - 1).
	MaxSafeInteger int64 = 9_007_199_254_740_991
	// JSONDepth is the deepest nesting of containers. The top-level object
	// is depth 1.
	JSONDepth = 8
	// JSONValues is the most values (scalars and containers) in one message.
	JSONValues = 100_000

	ProtocolNumberMin = 1
	ProtocolNumberMax = 65_535
	// IdentifierBytes limits build ids and image ids.
	IdentifierBytes = 128
	// VersionBytes limits guestVersion in hello.
	VersionBytes = 128
	// OSBytes limits os in hello.
	OSBytes = 256
	// StateBytes limits state in status.
	StateBytes   = 64
	StepIndexMin = 0
	StepIndexMax = 9_999
	// StepNameBytes limits a step's name.
	StepNameBytes = 256
	// ScriptBytes limits a step's script.
	ScriptBytes = 128 * 1024
	// TimeoutMsMin and TimeoutMsMax bound a step's timeoutMs: up to 24 hours.
	TimeoutMsMin int64 = 1
	TimeoutMsMax int64 = 86_400_000
	// ExitCodeMin is the exit code the guest sends for a step ended by a
	// signal or a timeout.
	ExitCodeMin = -1
	ExitCodeMax = 255
	// CACertificateBytes limits caCertificate in configureBuild, PEM text.
	CACertificateBytes = 16 * 1024
	// EnvironmentEntries limits the entries of environment in configureBuild.
	EnvironmentEntries = 64
	// EnvironmentNameBytes limits an environment variable's name.
	EnvironmentNameBytes = 128
	// EnvironmentValueBytes limits an environment variable's value.
	EnvironmentValueBytes = 2 * 1024
	// PathBytes limits an absolute path: projectPath in cleanImage.
	PathBytes = 4_096
	// Packages limits the entries of packages in manifest.
	Packages = 2_048
	// RuntimeVersions limits the entries of runtimeVersions in manifest.
	RuntimeVersions = 64
	// ManifestFieldBytes limits name and version of a package or a runtime.
	ManifestFieldBytes = 64
	// ArchitectureBytes limits a package's architecture, for example arm64,
	// all or musl-linux-arm64.
	ArchitectureBytes = 16
	// SetuidFiles limits the entries of setuidFiles in manifest.
	SetuidFiles = 128
	// SetuidPathBytes limits the path of a setuid entry.
	SetuidPathBytes = 256
	// SetuidModeDigits is the number of octal digits of a setuid entry's
	// mode: special bits, then owner, group, other.
	SetuidModeDigits = 4
	// StepOutputBytes limits the output bytes in one stepOutput event,
	// before base64.
	StepOutputBytes = 64 * 1024

	// UserNameBytes limits guestUser name in configureRun.
	UserNameBytes = 32
	// UserIDMin and UserIDMax bound the guest user's uid and gid. Root (0) and
	// the no-user id (65535) are refused.
	UserIDMin int64 = 1
	UserIDMax int64 = 65_534
	// ArgvEntries limits the entries of argv in configureRun.
	ArgvEntries = 64
	// ArgumentBytes limits one entry of argv.
	ArgumentBytes = 1_024
	// VMLocalFolders limits the entries of vmLocalFolders in configureRun.
	VMLocalFolders = 64
	// RelativePathBytes limits a relative path: a VM-local folder or a home
	// file.
	RelativePathBytes = 512
	// HomeFiles limits the entries of homeFiles in configureRun.
	HomeFiles = 16
	// HomeFilesBytes limits the content of all home files together, before
	// base64.
	HomeFilesBytes = 256 * 1024
	// HomeFileModeDigits is the number of octal digits of a home file's mode;
	// the first is 0.
	HomeFileModeDigits = 4
	// TermBytes limits term in startAgent.
	TermBytes = 64
	// TerminalDimensionMin and TerminalDimensionMax bound rows and columns.
	TerminalDimensionMin int64 = 1
	TerminalDimensionMax int64 = 65_535
	// AgentExitCodeMax bounds code in agentExited and in the exit frame.
	AgentExitCodeMax int64 = 255
	// AgentSignalMax bounds signal in agentExited and in the exit frame.
	AgentSignalMax int64 = 64
	// TerminalPayloadBytes limits the payload of a terminal frame.
	TerminalPayloadBytes = 64 * 1024
	// FrozenMax bounds frozen in flushed: the most processes Linux can
	// have (PID_MAX_LIMIT on a 64-bit kernel). A flush token is an
	// identifier of at most IdentifierBytes.
	FrozenMax int64 = 4_194_304

	// Context plan, stage 3 (rulings S1, S6, S7).

	// SystemFiles limits the entries of systemFiles in configureRun.
	SystemFiles = 4
	// SystemFilesBytes limits the content of all system files together,
	// before base64. 8 KiB keeps the worst configureRun within
	// MaxPayload-MessageRoom.
	SystemFilesBytes = 8 * 1024
	// SystemFilePathBytes limits the absolute path of a system file.
	SystemFilePathBytes = 256
	// ContextFiles limits the entries of contextFiles in configureRun.
	ContextFiles = 16
	// ContextIDBytes limits the id of a context entry.
	ContextIDBytes = 32
	// ContextListFiles limits the files of one contextListed.
	ContextListFiles = 64
	// ContextIndexMax bounds index in contextRead, from 0.
	ContextIndexMax int64 = ContextListFiles - 1
	// ContextDataBytes limits data in contextData, before base64: the start
	// of the file (ruling S7).
	ContextDataBytes = 256 * 1024

	// The access requests of aviary-request (next version plan, task C5).
	// Spec is silent: every number but AccessInputBytes and
	// AccessReasonBytes, which are the plan's. They are not in the shared
	// limits fixture: the host checks the same bounds again.
	//
	// AccessInputBytes limits the one line a client writes to the access
	// socket, without its line feed.
	AccessInputBytes = 2_048
	// AccessTargetBytes limits target in accessRequest: a host name, a port
	// or a folder path.
	AccessTargetBytes = 1_024
	// AccessReasonBytes limits reason in accessRequest after it is cleaned
	// (rule R-C2: cut to 500 bytes of valid UTF-8).
	AccessReasonBytes = 500
	// AccessPortMax bounds port in accessRequest; 0 means no port.
	AccessPortMax int64 = 65_535

	// The containers of the run's VM (next version plan, task K4). The
	// rows, text and chunk bounds are the plan's; the rest is marked. Like
	// the access bounds they are not in the shared limits fixture: the host
	// checks the same bounds again.
	//
	// ContainerRows limits the rows of containers.
	ContainerRows = 200
	// ContainerTextBytes limits each text of a row (name, image, ports,
	// project) after it is cleaned. The worst containers message, each text
	// at twice its length in JSON, is about 450 KB.
	ContainerTextBytes = 256
	// ContainerLogBytes limits data in containerLog, before base64.
	ContainerLogBytes = 32 * 1024
	// ContainerIDMinBytes and ContainerIDMaxBytes bound a container id: 12
	// to 64 lowercase hexadecimal digits.
	ContainerIDMinBytes = 12
	ContainerIDMaxBytes = 64
	// ContainerExitCodeMin and ContainerExitCodeMax bound exitCode in a
	// row. Spec is silent: -1 stands for an exit code Podman did not give or
	// gave out of range.
	ContainerExitCodeMin int64 = -1
	ContainerExitCodeMax int64 = 255
)
