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

	// FirstUnprivilegedPort is the first port an unprivileged guest process
	// may bind. Every guest port is below it.
	FirstUnprivilegedPort uint32 = 1024
)

// ProtocolNumber is the guest protocol number this build speaks (amendment
// B13). The guest sends it in hello. Raise it on any change of a message or
// a frame rule once a guest has shipped. The host accepts the current number
// and the previous one. No guest has shipped yet, so the protocol is still
// 1: no image with an older form of a message exists.
const ProtocolNumber = 1

// Length and range limits of the guest protocol (spec 7.7: strict schema).
//
// Spec is silent: every number here. They are the numbers of the Swift side
// (GuestLimits in AviaryKit) and are mirrored in
// tests/fixtures/vsock/limits.json, which the Swift and Go tests both check.
// String lengths count UTF-8 bytes.
const (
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
	ScriptBytes = 512 * 1024
	// TimeoutMsMin and TimeoutMsMax bound a step's timeoutMs: up to 24 hours.
	TimeoutMsMin int64 = 1
	TimeoutMsMax int64 = 86_400_000
	// ExitCodeMin is the exit code the guest sends for a step ended by a
	// signal or a timeout.
	ExitCodeMin = -1
	ExitCodeMax = 255
	// CACertificateBytes limits caCertificate in configureBuild, PEM text.
	CACertificateBytes = 64 * 1024
	// EnvironmentEntries limits the entries of environment in configureBuild.
	EnvironmentEntries = 256
	// EnvironmentNameBytes limits an environment variable's name.
	EnvironmentNameBytes = 256
	// EnvironmentValueBytes limits an environment variable's value.
	EnvironmentValueBytes = 32 * 1024
	// PathBytes limits an absolute path: projectPath and each of setuidFiles.
	PathBytes = 4_096
	// Packages limits the entries of packages in manifest.
	Packages = 16_384
	// RuntimeVersions limits the entries of runtimeVersions in manifest.
	RuntimeVersions = 256
	// ManifestFieldBytes limits name and version of a manifest entry, and a
	// package's architecture.
	ManifestFieldBytes = 256
	// SetuidFiles limits the entries of setuidFiles in manifest.
	SetuidFiles = 4_096
	// SetuidModeDigits is the number of octal digits of a setuid entry's
	// mode: special bits, then owner, group, other.
	SetuidModeDigits = 4
	// StepOutputBytes limits the output bytes in one stepOutput event,
	// before base64.
	StepOutputBytes = 64 * 1024
)
