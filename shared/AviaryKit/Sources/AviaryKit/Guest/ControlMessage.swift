import Foundation

// The control messages for M1, on port 1020.
//
// Every message is one JSON object in one frame of type `MessageFrameType.json`. The object has
// a `type` member with the message name and one member per field, named in camelCase from the
// words. Every field is required. A missing field, an unknown
// field, an unknown type and a value of the wrong kind are refused. The host writes canonical
// JSON (RFC 8785) and reads any valid JSON. The fixtures in `tests/fixtures/vsock/` bind the
// Swift and Go sides.
//
// Run-VM messages: `agentExited`, `configureRun`, `startAgent` and `signal` are
// read and written here. `configureRun` carries `persist`, the home
// folders whose saved state the bulk channel moves. `restoreState` and `collectState`
// are in `BulkFrame.swift` as `AgentStateRequest`; the guest answers them with `status`.
// `flush` and `flushed` frame the checkpoint. `sensorState` is a later
// milestone and is refused as unknown.

// MARK: Protocol number

/// The guest protocol number. `aviary-guest` sends it in `hello`.
public enum GuestProtocol {
    /// The number this build speaks. Raise it on any change of a message or a frame rule once
    /// a guest has shipped. Protocol 2 adds `flush` and `flushed`. A
    /// guest of protocol 1 is still accepted; it refuses `flush` as unknown. Protocol 3
    /// adds the shell terminals on port 1019; a guest of protocol 2 is still
    /// accepted and has none. Protocol 4 adds the further folders (`volumes` in
    /// `configureRun`); a guest of protocol 3 is still accepted for a
    /// run without them, and the field is sent only when the list is not empty. Protocol 5 adds
    /// port forwarding (port 1018 and `forwardPorts` in `configureRun`); a guest of protocol 4 is still accepted and forwards nothing, and the field is sent
    /// only when the list is not empty. Protocol 6 adds the root-owned system files and the
    /// context entries (`systemFiles` and `contextFiles` in `configureRun`, the messages
    /// `contextList`, `contextRead`, `contextListed` and `contextData`); a guest of protocol 5 is still accepted and has neither, and both
    /// fields are sent only when the list is not empty. Protocol 7 adds the image session
    /// (`configureSession`, and `sessionCleaned` as the answer to `cleanImage` in a session;
    /// ); a guest of protocol 6 has no image session. Protocol 8
    /// adds `permissionMode`, the agent's permission mode as a hook reported it; a guest of protocol 6 or 7 sends none and gets no `report-mode` hook, so
    /// the panel keeps its tier 1 wording. Protocol 9 adds `accessRequest` (guest to host) and
    /// `accessAnswer` (host to guest): the agent asks the person for access with
    /// `aviary-request`; a guest of protocol 8 or older never sends
    /// the request. Protocol 10 adds the containers of a run VM: `containers` and
    /// `containerLog` (guest to host), `containerWatch`, `containerLogWatch` and
    /// `containerAction` (host to guest). The guest sends container frames
    /// only while the host watches, so a host of protocol 9 or older gets none. Protocol 11
    /// adds Direct mount: `filesystemMode` `direct` and `protectedPaths` in `configureRun`, and the access kind `path`; a `direct` run is sent only to a
    /// guest of protocol 11 or newer, and `protectedPaths` only when the list is not empty.
    /// Protocol 12 adds the SSH gate: vsock port 1017 and `ssh` in `configureRun`; `ssh` is sent only to a guest of protocol 12 or newer. It also adds
    /// `directRoots` in `configureRun`: several Mac folders shared
    /// with Direct mount, sent only to a guest of protocol 12 or newer.
    /// Protocol 13 adds the agent browser: vsock port 1016 and the messages of
    /// `BrowserMessage.swift`; the host connects to the browser
    /// port only for a guest of protocol 13 or newer.
    /// Protocol 14 adds `containersOff` in `configureRun`: the guest
    /// leaves out the user's Podman socket and makes the container programs root-only; sent
    /// only to a guest of protocol 14 or newer.
    /// Protocol 15 marks a guest whose `aviary-guest` has `hook sift`; the host
    /// writes that hook only for a guest of protocol 15 or newer. It also adds `siftReport`, guest
    /// to host (`SiftReport.swift`).
    /// Protocol 16 raises the `systemFiles` limits from 4 entries and 8 KiB to 16 entries and
    /// 32 KiB, and home files fall from 256 KiB to 224 KiB to pay for it (lean context); `GuestLimits.systemFiles(forProtocol:)` and
    /// `GuestLimits.systemFilesBytes(forProtocol:)` give the limits a guest takes.
    /// Protocol 17 adds the SSH agent socket: `sshAgent` in `configureRun`,
    /// sent only when true and only to a guest of protocol 17 or newer, and `sshAgentRequest`
    /// (guest to host) and `sshAgentReply` (host to guest).
    /// Protocol 18 changes no message. It marks a guest that cleans a disk which boots again: system files no longer sent are removed and the VM-local folders are
    /// named after their path. A kept disk is taken over only with such a guest.
    /// Protocol 19 adds `agentForm` in `configureRun`, sent only to a guest
    /// of protocol 19 or newer: an older one knows the agents by name.
    /// Guests of protocol 6 to 19 are accepted (`oldestAccepted`).
    public static let current = 19

    /// The oldest guest protocol this build accepts. B13 accepts the current protocol and the
    /// previous one; protocol 8 only adds a message the guest sends unasked, so a guest of
    /// protocol 6, accepted before it, stays accepted for builds and runs.
    public static let oldestAccepted = 6

    /// The first protocol with `permissionMode` and the `report-mode` hook.
    public static let firstPermissionModeProtocol = 8

    /// The first protocol with `accessRequest`, `accessAnswer` and `aviary-request`.
    public static let firstAccessRequestProtocol = 9

    /// The first protocol with the container frames.
    public static let firstContainersProtocol = 10

    /// The first protocol with Direct mount and `protectedPaths`.
    public static let firstDirectProtocol = 11

    /// The first protocol with the SSH gate: vsock port 1017 and `ssh` in `configureRun`.
    public static let firstSSHProtocol = 12

    /// The first protocol with the agent browser: vsock port 1016.
    public static let firstBrowserProtocol = 13

    /// The first protocol with `containersOff` in `configureRun`.
    public static let firstContainersOffProtocol = 14

    /// The first protocol with `aviary-guest hook sift`.
    public static let firstSiftProtocol = 15

    /// The first protocol with the larger `systemFiles` limits, the subagent files and the
    /// `read-gate` and `cap-effort` hooks (lean context).
    public static let firstLargeSystemFilesProtocol = 16

    /// The first protocol with the SSH agent socket: `sshAgent`, `sshAgentRequest` and
    /// `sshAgentReply`.
    public static let firstSSHAgentProtocol = 17

    /// The oldest guest whose kept disk a new run takes over.
    public static let firstKeptDiskProtocol = 18

    /// The first protocol with `configureRun.agentForm`.
    public static let firstAgentFormProtocol = 19

    /// The words for a guest older than the agent browser.
    public static let noBrowserMessage =
        "The run's guest does not have the agent browser; update Aviary's base image."

    /// The words for a guest older than the SSH gate.
    public static let noSSHMessage =
        "The run's guest does not have the SSH gate; update Aviary's base image."

    /// The first protocol with the image session.
    public static let firstImageSessionProtocol = 7

    /// The first protocol with port forwarding.
    public static let firstPortForwardProtocol = 5

    /// The first protocol with `systemFiles` in `configureRun`.
    public static let firstSystemFilesProtocol = 6

    /// The first protocol with `contextFiles` and the context messages.
    public static let firstContextFilesProtocol = 6

    /// The words for a guest older than port forwarding.
    public static let noPortForwardMessage =
        "This run's image is older than port forwarding. Start the run again to rebuild it."

    /// The first protocol with further folders.
    public static let firstVolumesProtocol = 4

    /// The words for a guest older than further folders.
    public static let noVolumesMessage =
        "This run's image is older than further folders (run.filesystem.volumes). Start the "
        + "run again to rebuild it, or remove the further folders."

    /// The first protocol with shell terminals.
    public static let firstShellProtocol = 3

    /// The words for a guest older than shell terminals.
    public static let noShellsMessage =
        "This run's image is older than shell terminals. Start the run again to rebuild it."

    /// The message for a guest older than the previous protocol.
    public static let olderGuestMessage =
        "This image was built with an older Aviary guest agent. Rebuild the image to use it."

    /// The message for a guest newer than this build.
    public static let newerGuestMessage =
        "This image's guest agent is newer than this version of Aviary. Update Aviary or "
        + "rebuild the image."

    // A later protocol that changes `hello` must still read the previous protocol's form:
    // `GuestControlMessage.decode` reads `protocolNumber` before the strict field check, so the
    // number decides which form applies, and a newer guest is told so instead of being refused
    // as a broken one.

    /// True when the host accepts `number`: the current protocol or the previous one,
    /// and, for this build's own current number, every protocol from `oldestAccepted` on.
    public static func accepts(_ number: Int, current: Int = GuestProtocol.current) -> Bool {
        guard number >= 1, number <= current else { return false }
        if number >= current - 1 { return true }
        return current == GuestProtocol.current && number >= oldestAccepted
    }

    /// Throws unless the host accepts `number`. An older guest waits for an image rebuild.
    public static func check(
        _ number: Int,
        current: Int = GuestProtocol.current
    ) throws(AviaryError) {
        if accepts(number, current: current) { return }
        // A guest newer than the host. It cannot be used either.
        let message = number > current ? newerGuestMessage : olderGuestMessage
        throw AviaryError(.invalidState, message: message)
    }
}

// MARK: Limits

/// Length and range limits of the guest protocol (strict schema).
///
/// Every number here. They are mirrored in `tests/fixtures/vsock/limits.json`,
/// which the Swift and Go tests both check. String lengths count UTF-8 bytes.
///
/// Every message that passes these limits fits in one frame (at most 1 MiB) with
/// `messageRoom` to spare. The worst case counts the JSON escapes: a control character takes 6
/// bytes (`\u0001`) and `"` or `\` takes 2, so a field that may hold control characters counts 6
/// times its length and a single-line field twice. The largest messages, worst case:
///
/// - `manifest`: 2,048 packages of 64-byte names and versions with 16-byte architectures,
///   64 runtimes of 64-byte names and versions, 128 setuid files of 256-byte paths: about
///   862 KB.
/// - `configureBuild`: a 16 KiB CA and 64 variables of 128-byte names and 2 KiB values: about
///   893 KB.
/// - `provisionStep`: a 128 KiB script and a 256-byte name: about 787 KB.
///
/// A real machine can go beyond them, for example with more than 2,048 packages. The sender then
/// fails that one operation at once with a clear message (the guest answers `collectManifest`
/// with status `manifestFailed`); it never sends a message the frame cannot carry.
public enum GuestLimits {
    /// The bytes every valid message leaves free in its frame, at the least.
    public static let messageRoom = 64 * 1024
    /// The largest integer JSON carries exactly in an IEEE 754 double (2^53 - 1).
    public static let maxSafeInteger = 9_007_199_254_740_991
    /// Containers nested deeper than this are refused. The top-level object is depth 1.
    public static let jsonDepth = 8
    /// Values (scalars and containers) in one message.
    public static let jsonValues = 100_000

    /// `protocolNumber` in `hello`.
    public static let protocolNumber: ClosedRange<Int> = 1...65_535
    /// Build ids and image ids.
    public static let identifierBytes = 128
    /// `guestVersion` in `hello`.
    public static let versionBytes = 128
    /// `os` in `hello`.
    public static let osBytes = 256
    /// `state` in `status`.
    public static let stateBytes = 64
    /// A step's `index`.
    public static let stepIndex: ClosedRange<Int> = 0...9_999
    /// A step's `name`.
    public static let stepNameBytes = 256
    /// A step's `script`.
    public static let scriptBytes = 128 * 1024
    /// A step's `timeoutMs`: up to 24 hours.
    public static let timeoutMs: ClosedRange<Int> = 1...86_400_000
    /// `exitCode` in `stepResult`. The guest sends -1 for a step ended by a signal or a timeout.
    public static let exitCode: ClosedRange<Int> = -1...255
    /// `caCertificate` in `configureBuild`, PEM text.
    public static let caCertificateBytes = 16 * 1024
    /// Entries of `environment` in `configureBuild`.
    public static let environmentEntries = 64
    /// An environment variable's name.
    public static let environmentNameBytes = 128
    /// An environment variable's value.
    public static let environmentValueBytes = 2 * 1024
    /// An absolute path: `projectPath` in `cleanImage`.
    public static let pathBytes = 4_096
    /// Entries of `packages` in `manifest`.
    public static let packages = 2_048
    /// Entries of `runtimeVersions` in `manifest`.
    public static let runtimeVersions = 64
    /// `name` and `version` of a package or a runtime.
    public static let manifestFieldBytes = 64
    /// A package's `architecture`, for example `arm64`, `all` or `musl-linux-arm64`.
    public static let architectureBytes = 16
    /// Entries of `setuidFiles` in `manifest`.
    public static let setuidFiles = 128
    /// The `path` of a setuid entry.
    public static let setuidPathBytes = 256
    /// The octal digits of a setuid entry's `mode`: special bits, then owner, group, other.
    public static let setuidModeDigits = 4
    /// Output bytes in one `stepOutput` event, before base64.
    public static let stepOutputBytes = 64 * 1024

    // Image sessions. Every number below; they
    // mirror `SessionFoundFiles`, `SessionFoundFileBytes`, `PrivilegeFaultBytes` and
    // `SessionIdleSecondsMin`/`Max` of `guest/linux/internal/proto/control.go`.

    /// Entries of `foundFiles` in `sessionCleaned`.
    public static let sessionFoundFiles = 64
    /// One path of `foundFiles`.
    public static let sessionFoundFileBytes = 512
    /// `privilegeFault` in `sessionCleaned`.
    public static let privilegeFaultBytes = 512
    /// `idleSeconds` in `configureSession`: one minute to one day.
    public static let sessionIdleSeconds: ClosedRange<Int> = 60...86_400

    // Access requests. They mirror `AccessTargetBytes`,
    // `AccessReasonBytes` and `AccessPortMax` of `guest/linux/internal/proto/limits.go`; like
    // there, they are not in the shared limits fixture.

    /// `target` in `accessRequest`: a host name, a port or a folder path.
    public static let accessTargetBytes = 1_024
    /// `reason` in `accessRequest`, already cleaned by the guest (rule R-C2).
    public static let accessReasonBytes = 500
    /// `port` in `accessRequest`; 0 means no port.
    public static let accessPort: ClosedRange<Int> = 0...65_535

    // Containers of a run VM. They mirror the `Container...` limits of
    // `guest/linux/internal/proto/limits.go`; like the access limits, they are not in the
    // shared limits fixture.

    /// The rows of `containers`.
    public static let containerRows = 200
    /// Each text of a row (`name`, `image`, `ports`, `project`), cleaned by the guest.
    public static let containerTextBytes = 256
    /// `data` in `containerLog`, before base64.
    public static let containerLogBytes = 32 * 1024
    /// The longest SSH agent message in either direction, without its length prefix (guest
    /// protocol 17). In base64 it stays well within one frame.
    public static let sshAgentMessageBytes = 256 * 1024
    /// The length of a container id: lowercase hexadecimal digits.
    public static let containerIdBytes: ClosedRange<Int> = 12...64
    /// `exitCode` in a row; -1 when Podman gave none.
    public static let containerExitCode: ClosedRange<Int> = -1...255

    // Run VMs. Every number below.
    //
    // The worst case of `configureRun`, counted as above (a single-line string at twice its
    // length), is below `Frame.maxPayloadLength - messageRoom`; a test builds it. The largest
    // parts: 224 KiB of home files as base64 (about 306 KB), 64 variables of 128-byte names and
    // 2 KiB values (about 270 KB), 64 arguments of 1 KiB (about 131 KB) and a 16 KiB CA (about
    // 98 KB).

    /// A guest user name, such as `agent`.
    public static let userNameBytes = 32
    /// A guest user's `uid` and `gid`. Root is not a run user in v1.
    public static let userId: ClosedRange<Int> = 1...65_534
    /// Entries of `argv` in `configureRun`.
    public static let argvEntries = 64
    /// One argument of `argv`.
    public static let argumentBytes = 1_024
    /// The most arguments a client may send. The agent's own program and arguments take the rest
    /// of `argvEntries`, so a request that is over this is refused before a VM boots.
    public static let clientArguments = argvEntries - 16

    /// Whether `text` fits one `argv` entry as `configureRun` checks it: at most `argumentBytes`
    /// in UTF-8, and no control character except tab, line feed and carriage return.
    public static func acceptsArgument(_ text: String) -> Bool {
        text.utf8.count <= argumentBytes
            && text.unicodeScalars.allSatisfy {
                $0.value == 0x09 || $0.value == 0x0A || $0.value == 0x0D
                    || !((0x00...0x1F).contains($0.value) || (0x7F...0x9F).contains($0.value))
            }
    }
    /// Entries of `vmLocalFolders` in `configureRun`.
    public static let vmLocalFolders = 64
    /// A relative path: a VM-local folder or a home file's path.
    public static let relativePathBytes = 512
    /// Entries of `homeFiles` in `configureRun`.
    public static let homeFiles = 16
    /// The bytes of all home files together, before base64. 256 KiB up to protocol 15; 224
    /// KiB from protocol 16, which pays for the larger system files (lean context).
    /// A guest of protocol 15 takes 256 KiB, so the smaller bound is safe for it too.
    public static let homeFilesBytes = 224 * 1024
    /// The octal digits of a home file's `mode`. The first must be `0`: no special bits.
    public static let homeFileModeDigits = 4
    /// `term` in `startAgent`, for example `xterm-256color`.
    public static let termBytes = 64
    /// `columns` and `rows`: the terminal frame for a resize carries them in 16 bits.
    public static let terminalDimension: ClosedRange<Int> = 1...65_535
    /// `code` in `agentExited` and in the terminal's exit frame.
    public static let agentExitCode: ClosedRange<Int> = 0...255
    /// `signal` in `agentExited` and in the terminal's exit frame: a Linux signal number, or 0.
    public static let agentSignal: ClosedRange<Int> = 0...64
    /// The payload of a terminal frame.
    public static let terminalPayloadBytes = 64 * 1024
    /// `frozen` in `flushed`: the most processes Linux can have (`PID_MAX_LIMIT` on a 64-bit
    /// kernel). The flush `token` is an identifier of at most `identifierBytes`.
    public static let frozen: ClosedRange<Int> = 0...4_194_304

    // Context plan.

    /// Entries of `systemFiles` in `configureRun`, for a guest of
    /// `GuestProtocol.firstLargeSystemFilesProtocol` or later (lean context). The
    /// wire check uses these; the daemon sends an older guest no more than
    /// `systemFiles(forProtocol:)` allows.
    public static let systemFiles = 16
    /// The bytes of all system files together, before base64, for a guest of protocol 16 or
    /// later. 32 KiB, with 224 KiB of home files, keeps the worst `configureRun` within
    /// `Frame.maxPayloadLength - messageRoom`.
    public static let systemFilesBytes = 32 * 1024
    /// `agentForm` in `configureRun`, before base64.
    public static let agentFormBytes = 4 * 1024
    /// Entries of `systemFiles` that a guest of protocol 6 to 15 takes.
    public static let systemFilesBeforeLarge = 4
    /// The bytes of all system files together that a guest of protocol 6 to 15 takes.
    public static let systemFilesBytesBeforeLarge = 8 * 1024

    /// The most `systemFiles` entries a guest of `guestProtocol` takes: 0 before
    /// `GuestProtocol.firstSystemFilesProtocol`, 4 up to protocol 15, 16 from protocol 16.
    public static func systemFiles(forProtocol guestProtocol: Int) -> Int {
        if guestProtocol < GuestProtocol.firstSystemFilesProtocol { return 0 }
        if guestProtocol < GuestProtocol.firstLargeSystemFilesProtocol {
            return systemFilesBeforeLarge
        }
        return systemFiles
    }

    /// The most bytes of all system files together a guest of `guestProtocol` takes: 0 before
    /// `GuestProtocol.firstSystemFilesProtocol`, 8 KiB up to protocol 15, 32 KiB from 16.
    public static func systemFilesBytes(forProtocol guestProtocol: Int) -> Int {
        if guestProtocol < GuestProtocol.firstSystemFilesProtocol { return 0 }
        if guestProtocol < GuestProtocol.firstLargeSystemFilesProtocol {
            return systemFilesBytesBeforeLarge
        }
        return systemFilesBytes
    }
    /// The absolute path of a system file, below `/etc/`.
    public static let systemFilePathBytes = 256
    /// Entries of `contextFiles` in `configureRun`.
    public static let contextFiles = 16
    /// The `id` of a context entry: lowercase ASCII letters, digits and `-`.
    public static let contextIdBytes = 32
    /// Files in one `contextListed`.
    public static let contextListFiles = 64
    /// `index` in `contextRead`: a file of the entry's listing.
    public static let contextIndex: ClosedRange<Int> = 0...(contextListFiles - 1)
    /// `data` in `contextData`, before base64: the start of the file.
    public static let contextDataBytes = 256 * 1024
}

// MARK: Messages, guest to host

/// `hello`, the guest's first control message after the host connects.
public struct GuestHello: Sendable, Equatable, Hashable {
    /// The guest protocol number.
    public var protocolNumber: Int
    /// The `aviary-guest` version.
    public var guestVersion: String
    /// The guest system, for example the `PRETTY_NAME` of `/etc/os-release`.
    public var os: String
    /// When the guest booted, in microseconds since the epoch, by the guest's clock.
    public var bootTime: EpochMicroseconds
    /// The image id the guest reads from `/etc/aviary/image.json`. Information only.
    /// A guest without that file sends an empty string.
    public var imageId: String
    /// A random id that `aviary-guest` picks each time it starts. `bootTime` stays
    /// the same when the guest agent restarts within one boot; this id does not, so the host can
    /// tell the two runs apart and start the events channel's sequence numbers again.
    public var guestInstanceId: String
    /// The number of the first answer that follows this hello on this connection.
    /// The guest numbers its answers (`ready`, `status`, `stepResult`, `manifest`) from 1 in each
    /// run of `aviary-guest` and keeps each one until a later host message shows the host has
    /// read it. After a reconnect it sends the kept ones again, starting with this number, and
    /// the host drops those it already has.
    public var nextAnswer: Int

    /// The value of `guestInstanceId` when the caller gives none. A real guest always sends its
    /// own; the default keeps test guests short.
    public static let unknownInstanceId = "unknown"

    public init(
        protocolNumber: Int, guestVersion: String, os: String, bootTime: EpochMicroseconds,
        imageId: String, guestInstanceId: String = GuestHello.unknownInstanceId,
        nextAnswer: Int = 1
    ) {
        self.protocolNumber = protocolNumber
        self.guestVersion = guestVersion
        self.os = os
        self.bootTime = bootTime
        self.imageId = imageId
        self.guestInstanceId = guestInstanceId
        self.nextAnswer = nextAnswer
    }
}

/// `status`. Spec is silent on its fields: one short camelCase word for the guest's state.
public struct GuestStatus: Sendable, Equatable, Hashable {
    public var state: String

    public init(state: String) {
        self.state = state
    }
}

/// `heartbeat`, every 2 seconds on the control channel.
public struct GuestHeartbeat: Sendable, Equatable, Hashable {
    public var sequence: Int
    /// The guest's clock, in microseconds since the epoch.
    public var time: EpochMicroseconds

    public init(sequence: Int, time: EpochMicroseconds) {
        self.sequence = sequence
        self.time = time
    }
}

/// `stepResult`, the answer to `provisionStep`.
public struct StepResult: Sendable, Equatable, Hashable {
    public var index: Int
    public var exitCode: Int
    /// The manifest names its duration `durationMs`; the same unit is used here.
    public var durationMs: Int
    /// The sequence number of the last event the guest sent for this step on the events
    /// channel, or 0 when the step wrote no output. Step output and `stepResult` travel on two
    /// channels with no order between them, so the host ends the step only once it has the
    /// events up to this number.
    /// The field and its name, taken from the events channel's `sequence`.
    public var lastEventSequence: Int

    public init(index: Int, exitCode: Int, durationMs: Int, lastEventSequence: Int = 0) {
        self.index = index
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.lastEventSequence = lastEventSequence
    }
}

/// A name and a version: one installed package or one runtime.
public struct ManifestEntry: Sendable, Equatable, Hashable {
    public var name: String
    public var version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

/// One installed package, as `dpkg-query` reports it (`packages`).
public struct ManifestPackage: Sendable, Equatable, Hashable {
    public var name: String
    public var version: String
    /// The package's architecture, for example `arm64` or `all`.
    public var architecture: String

    public init(name: String, version: String, architecture: String) {
        self.name = name
        self.version = version
        self.architecture = architecture
    }
}

/// One file with the setuid or setgid bit (`setuid`).
public struct ManifestSetuidFile: Sendable, Equatable, Hashable {
    /// The absolute path inside the image.
    public var path: String
    /// The mode as four octal digits, special bits first (`4755`). The first digit has the
    /// setuid bit (4), the setgid bit (2) or both.
    public var mode: String

    public init(path: String, mode: String) {
        self.path = path
        self.mode = mode
    }

    /// True when the mode has the setuid bit.
    public var setuid: Bool { specialDigit & 4 != 0 }
    /// True when the mode has the setgid bit.
    public var setgid: Bool { specialDigit & 2 != 0 }

    private var specialDigit: UInt8 {
        guard let first = mode.utf8.first, (0x30...0x37).contains(first) else { return 0 }
        return first - 0x30
    }
}

/// `manifest`, the answer to `collectManifest`.
public struct GuestManifest: Sendable, Equatable, Hashable {
    /// The installed packages, from `dpkg-query`, in the order the guest sends them.
    public var packages: [ManifestPackage]
    public var runtimeVersions: [ManifestEntry]
    /// The files with the setuid or setgid bit, with their modes.
    public var setuidFiles: [ManifestSetuidFile]

    public init(
        packages: [ManifestPackage], runtimeVersions: [ManifestEntry],
        setuidFiles: [ManifestSetuidFile]
    ) {
        self.packages = packages
        self.runtimeVersions = runtimeVersions
        self.setuidFiles = setuidFiles
    }
}

/// A control message from the guest to the host (M1 set and `agentExited`).
///
/// `ready` and `status` are part of the message set; nothing says
/// when the guest sends them.
public enum GuestControlMessage: Sendable, Equatable, Hashable {
    case hello(GuestHello)
    case ready
    case status(GuestStatus)
    case heartbeat(GuestHeartbeat)
    case stepResult(StepResult)
    case manifest(GuestManifest)
    case agentExited(AgentExited)
    case flushed(Flushed)
    case contextListed(ContextListed)
    case contextData(ContextData)
    case sessionCleaned(SessionCleaned)
    /// Guest protocol 8: the agent's permission mode, unasked, when it changed. Only a value
    /// of `AgentLiveMode` decodes; any other is refused.
    case permissionMode(AgentLiveMode)
    /// Guest protocol 9: the agent asks the person for access (`aviary-request`). Untrusted:
    /// every field is a claim of the agent's process and the host checks it again.
    case accessRequest(GuestAccessRequest)
    /// Guest protocol 10: the containers of the agent's Podman, while the host watches.
    /// Untrusted: every text is the agent's.
    case containers([GuestContainerRow])
    /// Guest protocol 10: a chunk of one container's log, while the host watches it.
    case containerLog(GuestContainerLog)
    /// Guest protocol 15: the sums of Sift's reports of one rule. Untrusted numbers.
    case siftReport(GuestSiftReport)
    /// Guest protocol 17: one SSH agent message of the agent socket. Untrusted bytes.
    case sshAgentRequest(GuestSSHAgentRequest)

    /// The value of the `type` member.
    public var typeName: String {
        switch self {
        case .sessionCleaned: "sessionCleaned"
        case .hello: "hello"
        case .ready: "ready"
        case .status: "status"
        case .heartbeat: "heartbeat"
        case .stepResult: "stepResult"
        case .manifest: "manifest"
        case .agentExited: "agentExited"
        case .flushed: "flushed"
        case .contextListed: "contextListed"
        case .contextData: "contextData"
        case .permissionMode: "permissionMode"
        case .accessRequest: "accessRequest"
        case .containers: "containers"
        case .containerLog: "containerLog"
        case .siftReport: "siftReport"
        case .sshAgentRequest: "sshAgentRequest"
        }
    }
}

/// `sshAgentRequest`, guest protocol 17: one SSH agent message, without its length prefix. It
/// comes from the agent's side of the VM. The host sends the Mac's agent nothing it has not
/// checked itself, and a signature only after the person allowed it.
public struct GuestSSHAgentRequest: Sendable, Equatable, Hashable {
    /// Positive, unique among the requests in flight.
    public var id: Int
    /// 1 to `GuestLimits.sshAgentMessageBytes` bytes. On the wire it is canonical base64.
    public var message: [UInt8]

    public init(id: Int, message: [UInt8]) {
        self.id = id
        self.message = message
    }
}

/// `sshAgentReply`, guest protocol 17: the answer to the `sshAgentRequest` of the same id.
public struct GuestSSHAgentReply: Sendable, Equatable, Hashable {
    public var id: Int
    /// 1 to `GuestLimits.sshAgentMessageBytes` bytes, or nil, which means failure.
    public var message: [UInt8]?

    public init(id: Int, message: [UInt8]? = nil) {
        self.id = id
        self.message = message
    }
}

/// The state of a container row. The guest maps every Podman state to one of these.
public enum GuestContainerState: String, Sendable, Equatable, Hashable, CaseIterable {
    case running
    case exited
    case created
}

/// One container of the agent's Podman. It comes from the untrusted guest, which read it
/// from the agent's Podman: the decode refuses anything over a limit.
public struct GuestContainerRow: Sendable, Equatable, Hashable {
    /// 12 to 64 lowercase hexadecimal digits.
    public var id: String
    /// Cleaned texts of at most `GuestLimits.containerTextBytes`; each may be empty.
    public var name: String
    public var image: String
    /// For example `127.0.0.1:8080->80/tcp, 5432/tcp`.
    public var ports: String
    /// The Compose project.
    public var project: String
    public var state: GuestContainerState
    /// -1 to 255; -1 when Podman gave none.
    public var exitCode: Int
    /// Unix seconds; 0 means never started.
    public var startedAt: Int

    public init(
        id: String, name: String, image: String, ports: String, project: String,
        state: GuestContainerState, exitCode: Int, startedAt: Int
    ) {
        self.id = id
        self.name = name
        self.image = image
        self.ports = ports
        self.project = project
        self.state = state
        self.exitCode = exitCode
        self.startedAt = startedAt
    }
}

/// `containerLog`: a chunk of a container's log, bytes as Podman gave them.
public struct GuestContainerLog: Sendable, Equatable, Hashable {
    public var id: String
    /// Counts the chunks of one log watch from 0.
    public var sequence: Int
    /// 1 to `GuestLimits.containerLogBytes` bytes. On the wire it is canonical base64.
    public var data: [UInt8]

    public init(id: String, sequence: Int, data: [UInt8]) {
        self.id = id
        self.sequence = sequence
        self.data = data
    }
}

/// The outcome of a context request. Anything else is refused.
public enum ContextStatus: String, Sendable, Equatable, Hashable, CaseIterable {
    case ok
    case notFound
    case refused
    case failed
}

/// One file of a `contextListed`: its path relative to the entry and its size in bytes.
public struct ContextListedFile: Sendable, Equatable, Hashable {
    /// Clean and relative, or empty when the entry is a file.
    public var name: String
    public var size: Int

    public init(name: String, size: Int) {
        self.name = name
        self.size = size
    }
}

/// `contextListed`, the guest's answer to `contextList`. It comes from the
/// untrusted guest: the decode refuses anything over a limit.
public struct ContextListed: Sendable, Equatable, Hashable {
    /// The `request` of the `contextList` it answers.
    public var request: Int
    public var status: ContextStatus
    /// Empty unless `status` is `ok`.
    public var files: [ContextListedFile]

    public init(request: Int, status: ContextStatus, files: [ContextListedFile]) {
        self.request = request
        self.status = status
        self.files = files
    }
}

/// `contextData`, the guest's answer to `contextRead`: the start of one file and
/// its full size. It comes from the untrusted guest.
public struct ContextData: Sendable, Equatable, Hashable {
    /// The `request` of the `contextRead` it answers.
    public var request: Int
    public var status: ContextStatus
    /// The file's full size in bytes; 0 unless `status` is `ok`.
    public var size: Int
    /// At most `GuestLimits.contextDataBytes` from the file's start; empty unless `status` is
    /// `ok`. On the wire it is canonical base64.
    public var data: [UInt8]
    /// True exactly when `data` is shorter than `size`.
    public var truncated: Bool

    public init(
        request: Int, status: ContextStatus, size: Int, data: [UInt8], truncated: Bool
    ) {
        self.request = request
        self.status = status
        self.size = size
        self.data = data
        self.truncated = truncated
    }
}

/// `accessRequest`, guest protocol 9: the agent asks for access with `aviary-request`. It comes
/// from the untrusted guest: the decode refuses anything over a limit.
public struct GuestAccessRequest: Sendable, Equatable, Hashable {
    /// Made by the guest, echoed in `accessAnswer`: an identifier of at most
    /// `GuestLimits.identifierBytes`.
    public var id: String
    public var kind: AccessRequestKind
    /// One line of at most `GuestLimits.accessTargetBytes`.
    public var target: String
    /// 0 to 65,535; 0 means none.
    public var port: Int
    /// The agent's text, at most `GuestLimits.accessReasonBytes`; may be empty.
    public var reason: String
    /// Only for `root`: the guest found that the command runs a shell
    /// or interpreter, or names a path the agent can change, so allowing it once gives the agent
    /// full root. An optional member `fullRoot`, sent only when true.
    public var fullRoot: Bool

    public init(
        id: String, kind: AccessRequestKind, target: String, port: Int, reason: String,
        fullRoot: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.target = target
        self.port = port
        self.reason = reason
        self.fullRoot = fullRoot
    }
}

/// `sessionCleaned`, the guest's answer to `cleanImage` in an image session once the project
/// copy is unmounted and the cleanup passed. It comes from the
/// untrusted guest: the decode refuses anything over a limit.
public struct SessionCleaned: Sendable, Equatable, Hashable {
    /// The credential files found, by path only: clean absolute paths, at most
    /// `GuestLimits.sessionFoundFiles` of `GuestLimits.sessionFoundFileBytes` each.
    public var foundFiles: [String]
    /// Why the `agent` user has root rights, or nil for none. On the wire nil is `""`, so an
    /// empty text is refused here to keep one form.
    public var privilegeFault: String?

    public init(foundFiles: [String], privilegeFault: String?) {
        self.foundFiles = foundFiles
        self.privilegeFault = privilegeFault
    }
}

// MARK: Messages, host to guest (build VMs)

/// `configureBuild`, the first message to a build VM.
public struct ConfigureBuild: Sendable, Equatable, Hashable {
    public var buildId: String
    /// The build's CA certificate as PEM. An empty string means no CA, which is
    /// the M1 case (the build CA comes with M3).
    public var caCertificate: String
    /// The build's environment, set for every step.
    public var environment: [String: String]

    public init(buildId: String, caCertificate: String, environment: [String: String]) {
        self.buildId = buildId
        self.caCertificate = caCertificate
        self.environment = environment
    }
}

/// `provisionStep`, one numbered build step.
public struct ProvisionStep: Sendable, Equatable, Hashable {
    public var index: Int
    public var name: String
    /// Run by `/bin/bash -euo pipefail` as root in `/root`.
    public var script: String
    /// The step's timeout. The default is 30 minutes; the unit is milliseconds, as
    /// for `durationMs`.
    public var timeoutMs: Int

    public init(index: Int, name: String, script: String, timeoutMs: Int) {
        self.index = index
        self.name = name
        self.script = script
        self.timeoutMs = timeoutMs
    }
}

/// `cleanImage`, the cleanup.
public struct CleanImage: Sendable, Equatable, Hashable {
    /// The project's absolute path, which must not exist in the image.
    /// A base build has no project and sends an empty string.
    public var projectPath: String

    public init(projectPath: String) {
        self.projectPath = projectPath
    }
}

// MARK: Messages, run VMs

/// The filesystem mode of a run: the Isolated workspace or, from guest
/// protocol 11, Direct mount.
public enum RunFilesystemMode: String, Sendable, Equatable, Hashable, CaseIterable {
    case isolated
    case direct
}

/// Whether one of the agent's standard streams is a terminal on the Mac or a pipe.
public enum AgentStream: String, Sendable, Equatable, Hashable, CaseIterable {
    case tty
    case pipe
}

/// A signal the host may send to the agent, by name (`signal` control message).
public enum RunSignal: String, Sendable, Equatable, Hashable, CaseIterable {
    case term = "TERM"
    case int = "INT"
    case hup = "HUP"
    case quit = "QUIT"
    case kill = "KILL"

    /// The signal number as Linux numbers it.
    public var number: UInt8 {
        switch self {
        case .hup: 1
        case .int: 2
        case .quit: 3
        case .kill: 9
        case .term: 15
        }
    }

    /// The signal with this Linux number, or `nil`.
    public init?(number: UInt8) {
        guard let match = Self.allCases.first(where: { $0.number == number }) else { return nil }
        self = match
    }
}

/// The user the agent runs as in the guest (`configureRun`).
public struct RunGuestUser: Sendable, Equatable, Hashable {
    public var name: String
    public var uid: Int
    public var gid: Int
    public var home: String

    public init(name: String, uid: Int, gid: Int, home: String) {
        self.name = name
        self.uid = uid
        self.gid = gid
        self.home = home
    }
}

/// One file the guest writes into the agent user's home before the agent starts.
public struct RunHomeFile: Sendable, Equatable, Hashable {
    /// The path relative to the home folder.
    public var path: String
    /// Four octal digits; the first is `0`.
    public var mode: String
    /// The content. On the wire it is canonical base64.
    public var data: [UInt8]

    public init(path: String, mode: String, data: [UInt8]) {
        self.path = path
        self.mode = mode
        self.data = data
    }
}

/// One root-owned file the guest writes below `/etc/` before the agent starts.
public struct RunSystemFile: Sendable, Equatable, Hashable {
    /// Absolute, clean, below `/etc/`.
    public var path: String
    /// `0644` or `0600`.
    public var mode: String
    /// The content. On the wire it is canonical base64.
    public var data: [UInt8]

    /// The modes a system file may have.
    public static let modes: Set<String> = ["0644", "0600"]

    public init(path: String, mode: String, data: [UInt8]) {
        self.path = path
        self.mode = mode
        self.data = data
    }
}

/// The folder a context entry's path is relative to.
public enum RunContextBase: String, Sendable, Equatable, Hashable, CaseIterable {
    case home
    case workspace
}

/// One context entry of `configureRun`: a file or a folder the host may list and
/// read by `id`. No path comes from the client.
public struct RunContextFile: Sendable, Equatable, Hashable {
    /// Lowercase ASCII letters, digits and `-`, 1 to `GuestLimits.contextIdBytes` bytes.
    public var id: String
    public var base: RunContextBase
    /// Clean and relative to `base`.
    public var path: String
    /// True for a folder, false for a file.
    public var folder: Bool

    public init(id: String, base: RunContextBase, path: String, folder: Bool) {
        self.id = id
        self.base = base
        self.path = path
        self.folder = folder
    }
}

/// `configureRun`, the first message to a run VM.
/// The SSH gate of a run: the one public key the guest accepts.
public struct ConfigureRunSSH: Sendable, Equatable, Hashable {
    /// One OpenSSH public key line, `ssh-ed25519 ...`.
    public var authorizedKey: String

    /// The key must start with this.
    public static let keyPrefix = "ssh-ed25519 "
    /// The longest key, in bytes.
    public static let maxKeyBytes = 512

    public init(authorizedKey: String) { self.authorizedKey = authorizedKey }
}

public struct ConfigureRun: Sendable, Equatable, Hashable {
    /// The value `shareTag` must have.
    public static let shareTagValue = "share"
    /// The value `workspaceSubpath` must have.
    public static let workspaceSubpathValue = "workspace"

    public var runId: String
    public var filesystemMode: RunFilesystemMode
    public var shareTag: String
    /// The project root's absolute path on the Mac, where the workspace is bound in the guest.
    public var mountPath: String
    public var workspaceSubpath: String
    public var guestUser: RunGuestUser
    /// Absolute, equal to `mountPath` or below it.
    public var workingFolder: String
    public var environment: [String: String]
    /// The program and its arguments; at least one.
    public var argv: [String]
    /// PEM text. Empty until M3.
    public var caCertificate: String
    /// Paths relative to `mountPath` that are bound to empty folders on the VM's own disk.
    public var vmLocalFolders: [String]
    public var homeFiles: [RunHomeFile]
    /// Home folders whose state is restored before the agent starts and saved after it ends:
    /// each `~/` and a clean relative path (the folders to persist).
    public var persist: [String]
    /// The further folders, bound read-only in the guest. On the wire only when
    /// not empty (guest protocol 4).
    public var volumes: [RunVolume]
    /// The guest TCP ports the host may forward to; the guest refuses a forwarded
    /// connection to any other port. On the wire only when not empty (guest protocol 5).
    public var forwardPorts: [Int]
    /// Root-owned files below `/etc/`. On the wire only when not empty (guest
    /// protocol 6).
    public var systemFiles: [RunSystemFile]
    /// The context entries the host may list and read. On the wire only when not
    /// empty (guest protocol 6).
    public var contextFiles: [RunContextFile]
    /// The protected paths of a Direct mount run, relative to `mountPath`, that the guest binds
    /// read-only. Only with `filesystemMode` `direct`; on the
    /// wire only when not empty (guest protocol 11).
    public var protectedPaths: [String]
    /// The SSH gate of the run. On the wire only when set (guest
    /// protocol 12).
    public var ssh: ConfigureRunSSH?
    /// The Mac folders of a Direct mount run of several roots, each
    /// bound at its own Mac path. Only with `filesystemMode` `direct`, and then `mountPath` is
    /// the first root's. On the wire only when not empty (guest protocol 12).
    public var directRoots: [DirectRootMount]
    /// Set when the run's `features.containers` is off: the guest
    /// starts no Podman socket for the agent's user and makes podman and docker root-only.
    /// On the wire only when set (guest protocol 14); absent means containers on.
    public var containersOff: Bool
    /// Makes the guest open the SSH agent socket and set `SSH_AUTH_SOCK`.
    /// On the wire only when set (guest protocol 17); absent means off.
    public var sshAgent: Bool
    /// What the guest must know of the agent, as JSON (`GuestAgentForm`). On the wire only when not
    /// empty (guest protocol 19).
    public var agentForm: [UInt8]

    /// At most this many Direct mount roots.
    public static let maxDirectRoots = 32
    /// The folder every Direct mount root of several lies below.
    public static let directRootsBase = "/Users/"
    /// The sub-folder of the share of the Direct mount root at `index` (from 0).
    public static func directRootSubpath(_ index: Int) -> String { "root\(index)" }

    /// At most this many protected paths.
    public static let maxProtectedPaths = 64
    /// The longest protected path, in bytes of UTF-8.
    public static let protectedPathBytes = 255

    /// At most this many further folders.
    public static let maxVolumes = 8
    /// At most this many forwarded ports.
    public static let maxForwardPorts = 16
    /// The range of a forwarded guest port.
    public static let forwardPortRange = 1...65535
    /// The share's folder that holds the further folders: `volumes/<n>`, n from 1.
    public static let volumesFolder = "volumes"

    /// Places the guest never mounts a folder on, at, below or above (mirror of
    /// `refusedMountRoots` in `guest/linux/internal/proto/run.go`). The guest user's home is
    /// refused too.
    public static let refusedMountRoots = [
        "/bin", "/boot", "/dev", "/etc", "/lib", "/lib64", "/proc", "/run", "/sbin", "/sys",
        "/usr", "/var/lib/aviary", "/mnt/share",
    ]
    /// Refused for a further folder only, on top of `refusedMountRoots` (mirror of
    /// `VolumeRefusedMountRoots` in `guest/linux/internal/proto/run.go`): `/opt` holds the
    /// guest's Node, `/tmp` is the guest's own, and `/var` holds `/var/run`, a link to `/run`.
    /// The workspace's own rule does not use this list.
    public static let volumeRefusedMountRoots = ["/opt", "/tmp", "/var"]

    /// The sub-folder of the share of the further folder at `index` (from 0).
    public static func volumeSubpath(_ index: Int) -> String {
        "\(volumesFolder)/\(index + 1)"
    }

    /// The components of `path` once cleaned as Go's `path.Clean` does: no empty part, no
    /// `.`, and `..` takes off the part before it (never above the root).
    public static func cleanComponents(_ path: String) -> [Substring] {
        var out: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !out.isEmpty { out.removeLast() }
                continue
            }
            out.append(part)
        }
        return out
    }

    /// True when `a` and `b` are equal or one lies below the other, by whole components of
    /// the cleaned paths.
    public static func overlaps(_ a: String, _ b: String) -> Bool {
        let x = cleanComponents(a)
        let y = cleanComponents(b)
        let n = min(x.count, y.count)
        return Array(x.prefix(n)) == Array(y.prefix(n))
    }

    /// Why the guest would refuse `path` as the mount path of a further folder, or nil. The
    /// same rule as `MountPathRefusal` of the guest: not `/`, and no overlap with a refused
    /// root, a root refused for further folders, or `home`, by cleaned components.
    public static func mountPathRefusal(_ path: String, home: String) -> String? {
        if cleanComponents(path).isEmpty { return "is the root folder" }
        for root in [home] + refusedMountRoots + volumeRefusedMountRoots
        where overlaps(path, root) {
            return "overlaps \(root), which the VM keeps for itself"
        }
        return nil
    }

    public init(
        runId: String, filesystemMode: RunFilesystemMode = .isolated,
        shareTag: String = ConfigureRun.shareTagValue, mountPath: String,
        workspaceSubpath: String = ConfigureRun.workspaceSubpathValue,
        guestUser: RunGuestUser, workingFolder: String, environment: [String: String],
        argv: [String], caCertificate: String, vmLocalFolders: [String],
        homeFiles: [RunHomeFile], persist: [String] = [], volumes: [RunVolume] = [],
        forwardPorts: [Int] = [], systemFiles: [RunSystemFile] = [],
        contextFiles: [RunContextFile] = [], protectedPaths: [String] = [],
        ssh: ConfigureRunSSH? = nil, directRoots: [DirectRootMount] = [],
        containersOff: Bool = false,
        sshAgent: Bool = false, agentForm: [UInt8] = []
    ) {
        self.agentForm = agentForm
        self.containersOff = containersOff
        self.sshAgent = sshAgent
        self.directRoots = directRoots
        self.ssh = ssh
        self.protectedPaths = protectedPaths
        self.forwardPorts = forwardPorts
        self.systemFiles = systemFiles
        self.contextFiles = contextFiles
        self.volumes = volumes
        self.runId = runId
        self.filesystemMode = filesystemMode
        self.shareTag = shareTag
        self.mountPath = mountPath
        self.workspaceSubpath = workspaceSubpath
        self.guestUser = guestUser
        self.workingFolder = workingFolder
        self.environment = environment
        self.argv = argv
        self.caCertificate = caCertificate
        self.vmLocalFolders = vmLocalFolders
        self.homeFiles = homeFiles
        self.persist = persist
    }
}

/// One further folder of `configureRun`: the share's sub-folder that holds the
/// copy and the guest path it is bound onto, read-only. The path equals the Mac's path.
public struct RunVolume: Sendable, Equatable, Hashable {
    /// `volumes/<n>`, n from 1 in the order of the list.
    public var subpath: String
    public var mountPath: String

    public init(subpath: String, mountPath: String) {
        self.subpath = subpath
        self.mountPath = mountPath
    }
}

/// One Mac folder of a Direct mount run of several roots: the share's
/// entry that holds it and the guest path it is bound onto, read-write. The path equals the
/// Mac's path.
public struct DirectRootMount: Sendable, Equatable, Hashable {
    /// The most `writable` folders of one root.
    public static let maxWritable = 64

    /// `root<N>`, N from 0 in the order of the list.
    public var subpath: String
    public var mountPath: String
    /// Desktop run: absolute guest folders at or under `mountPath` that
    /// start read-write while the rest of the root is read-only. Nil or empty: none.
    public var writable: [String]?

    public init(subpath: String, mountPath: String, writable: [String]? = nil) {
        self.subpath = subpath
        self.mountPath = mountPath
        self.writable = writable
    }
}

/// `startAgent`: start the agent with these terminal settings.
public struct StartAgent: Sendable, Equatable, Hashable {
    public var columns: Int
    public var rows: Int
    public var term: String
    public var stdin: AgentStream
    public var stdout: AgentStream
    public var stderr: AgentStream

    public init(
        columns: Int, rows: Int, term: String, stdin: AgentStream, stdout: AgentStream,
        stderr: AgentStream
    ) {
        self.columns = columns
        self.rows = rows
        self.term = term
        self.stdin = stdin
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// `agentExited`, the guest's report that the agent has ended.
public struct AgentExited: Sendable, Equatable, Hashable {
    /// The exit code, 0 to 255.
    public var code: Int
    /// The Linux signal number that ended the agent, or 0 when none did.
    /// The code sent with a signal. The host uses `signal` first.
    public var signal: Int

    public init(code: Int, signal: Int) {
        self.code = code
        self.signal = signal
    }
}

/// `flush`, sent by the host right before it takes a checkpoint. The guest freezes what is left of the run's processes, syncs the share and answers
/// `flushed` with the same token.
public struct Flush: Sendable, Equatable, Hashable {
    /// The token's form. It is checked as the other identifiers are: ASCII
    /// letters, digits, `_`, `.` and `-`, 1 to `GuestLimits.identifierBytes` bytes.
    public var token: String

    public init(token: String) {
        self.token = token
    }
}

/// `flushed`, the guest's answer to `flush`. It comes from the untrusted guest: the host uses
/// it only to know that the guest answered in time.
public struct Flushed: Sendable, Equatable, Hashable {
    /// The token of the `flush` it answers.
    public var token: String
    /// The number of processes the guest stopped. Only the token is named
    /// only; `frozen` and `synced` are added for the record.
    public var frozen: Int
    /// Whether `syncfs` worked on the share and on the VM's own disk (root and home).
    public var synced: Bool

    public init(token: String, frozen: Int, synced: Bool) {
        self.token = token
        self.frozen = frozen
        self.synced = synced
    }
}

/// A control message from the host to a build VM or a run VM.
public enum HostControlMessage: Sendable, Equatable, Hashable {
    case configureBuild(ConfigureBuild)
    case provisionStep(ProvisionStep)
    case collectManifest
    case cleanImage(CleanImage)
    case poweroff
    case configureRun(ConfigureRun)
    case startAgent(StartAgent)
    case signal(RunSignal)
    case flush(Flush)
    case contextList(ContextList)
    case contextRead(ContextRead)
    case configureSession(ConfigureSession)
    /// Guest protocol 9: the answer to the `accessRequest` with `id`.
    case accessAnswer(GuestAccessAnswer)
    /// Guest protocol 10: send `containers` every two seconds (true) or stop.
    case containerWatch(Bool)
    /// Guest protocol 10: follow the log of a container (true) or stop.
    case containerLogWatch(GuestContainerLogWatch)
    /// Guest protocol 10: an action on a container of the last list the guest sent.
    case containerAction(GuestContainerAction)
    /// Guest protocol 17: the answer to the `sshAgentRequest` with `id`.
    case sshAgentReply(GuestSSHAgentReply)

    /// The value of the `type` member.
    public var typeName: String {
        switch self {
        case .configureSession: "configureSession"
        case .accessAnswer: "accessAnswer"
        case .containerWatch: "containerWatch"
        case .containerLogWatch: "containerLogWatch"
        case .containerAction: "containerAction"
        case .sshAgentReply: "sshAgentReply"
        case .configureBuild: "configureBuild"
        case .provisionStep: "provisionStep"
        case .collectManifest: "collectManifest"
        case .cleanImage: "cleanImage"
        case .poweroff: "poweroff"
        case .configureRun: "configureRun"
        case .startAgent: "startAgent"
        case .signal: "signal"
        case .flush: "flush"
        case .contextList: "contextList"
        case .contextRead: "contextRead"
        }
    }
}

/// `containerLogWatch`.
public struct GuestContainerLogWatch: Sendable, Equatable, Hashable {
    public var id: String
    public var on: Bool

    public init(id: String, on: Bool) {
        self.id = id
        self.on = on
    }
}

/// What `containerAction` asks for.
public enum GuestContainerActionKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case start
    case stop
    case restart
    case remove
}

/// `containerAction`. The guest acts only on an id of the last list it sent.
public struct GuestContainerAction: Sendable, Equatable, Hashable {
    public var id: String
    public var action: GuestContainerActionKind

    public init(id: String, action: GuestContainerActionKind) {
        self.id = id
        self.action = action
    }
}

/// How long an allowed `root` request holds: for this one command, or until the run
/// ends. The guest reads it to know when to take its sudoers file away again.
public enum GuestAccessGrant: String, Sendable, Equatable, Hashable, CaseIterable {
    case once
    case session
}

/// `accessAnswer`, guest protocol 9: the host's answer to an `accessRequest`. `allowed` is true
/// only when the person answered once, session or project. `grant` is set only for an allowed
/// `root` request; it is an optional field, so the guest protocol stays 9 and a
/// guest that does not know it ignores it.
public struct GuestAccessAnswer: Sendable, Equatable, Hashable {
    public var id: String
    public var allowed: Bool
    public var grant: GuestAccessGrant?

    public init(id: String, allowed: Bool, grant: GuestAccessGrant? = nil) {
        self.id = id
        self.allowed = allowed
        self.grant = grant
    }
}

/// `contextList`: list the files of one context entry.
public struct ContextList: Sendable, Equatable, Hashable {
    /// A number the answer echoes. Its range; 0 to `maxSafeInteger`.
    public var request: Int
    /// The `id` of an entry of `configureRun`'s `contextFiles`.
    public var entry: String

    public init(request: Int, entry: String) {
        self.request = request
        self.entry = entry
    }
}

/// `contextRead`: read the start of one file of a context entry, by its number in the
/// entry's listing.
public struct ContextRead: Sendable, Equatable, Hashable {
    /// A number the answer echoes.
    public var request: Int
    /// The `id` of an entry of `configureRun`'s `contextFiles`.
    public var entry: String
    /// The file's place in the listing, `GuestLimits.contextIndex`.
    public var index: Int

    public init(request: Int, entry: String, index: Int) {
        self.request = request
        self.entry = entry
        self.index = index
    }
}

/// `configureSession`, the first message to an image session VM:
/// the guest mounts the share at `mountPath` as for a run, installs the CA when one is
/// given and opens the shell port with a root shell. No agent starts.
public struct ConfigureSession: Sendable, Equatable, Hashable {
    /// The project's absolute path, with the rule of `ConfigureRun.mountPath`; it may not
    /// overlap `ConfigureRun.refusedMountRoots` nor `sessionRefusedMountRoots`.
    public var mountPath: String
    /// The build CA as PEM; an empty string means none.
    public var caCertificate: String
    /// The idle limit in seconds, `GuestLimits.sessionIdleSeconds`. The host enforces it.
    public var idleSeconds: Int

    /// Refused for a session's mount path on top of `ConfigureRun.refusedMountRoots`: the
    /// root shell's home (mirror of `SessionRefusedMountRoots` in the guest).
    public static let sessionRefusedMountRoots = ["/root"]

    public init(mountPath: String, caCertificate: String, idleSeconds: Int) {
        self.mountPath = mountPath
        self.caCertificate = caCertificate
        self.idleSeconds = idleSeconds
    }
}

// MARK: Encoding and decoding

/// A JSON message carried in one frame of type `MessageFrameType.json`.
public protocol GuestWireMessage: Sendable, Equatable {
    /// Decodes one message from a frame's payload. Throws an `AviaryError` for anything that is
    /// not exactly a valid message of this direction.
    static func decode(payload: [UInt8]) throws(AviaryError) -> Self
    /// The message as canonical JSON (RFC 8785). Throws when a field breaks a limit.
    func payload() throws(AviaryError) -> [UInt8]
}

extension GuestWireMessage {
    /// Decodes one message from a frame. Throws when the frame is not of type `json`.
    public static func decode(frame: Frame) throws(AviaryError) -> Self {
        guard frame.type == MessageFrameType.json else {
            throw GuestWireError.unknownFrameType(frame.type)
        }
        return try decode(payload: frame.payload)
    }

    /// The message in one frame.
    public func frame() throws(AviaryError) -> Frame {
        try Frame(type: MessageFrameType.json, payload: payload())
    }
}

extension GuestControlMessage: GuestWireMessage {
    static let context = "control, guest to host"

    public static func decode(payload: [UInt8]) throws(AviaryError) -> GuestControlMessage {
        try decode(payload: payload, protocolCurrent: GuestProtocol.current)
    }

    /// Decodes one message from a frame, for a host that speaks `protocolCurrent`.
    public static func decode(
        frame: Frame, protocolCurrent: Int
    ) throws(AviaryError) -> GuestControlMessage {
        guard frame.type == MessageFrameType.json else {
            throw GuestWireError.unknownFrameType(frame.type)
        }
        return try decode(payload: frame.payload, protocolCurrent: protocolCurrent)
    }

    /// Decodes one message for a host that speaks `protocolCurrent`.
    ///
    /// For a `hello`, the protocol number is read before the field check: a guest whose
    /// protocol the host does not accept gets the error of `GuestProtocol.check`, with the
    /// older or newer guest message of B13, even when its hello has other fields.
    public static func decode(
        payload: [UInt8], protocolCurrent: Int
    ) throws(AviaryError) -> GuestControlMessage {
        let (type, members) = try WireJSON.message(payload, context: context)
        let message: GuestControlMessage
        switch type {
        case "hello":
            if let number = helloProtocolNumber(members) {
                try GuestProtocol.check(number, current: protocolCurrent)
            }
            let f = try WireFields(
                members, type,
                keys: [
                    "protocolNumber", "guestVersion", "os", "bootTime", "imageId",
                    "guestInstanceId", "nextAnswer",
                ])
            message = .hello(
                GuestHello(
                    protocolNumber: try f.integer("protocolNumber"),
                    guestVersion: try f.string("guestVersion"),
                    os: try f.string("os"),
                    bootTime: EpochMicroseconds(try f.integer("bootTime")),
                    imageId: try f.string("imageId"),
                    guestInstanceId: try f.string("guestInstanceId"),
                    nextAnswer: try f.integer("nextAnswer")))
        case "ready":
            _ = try WireFields(members, type, keys: [])
            message = .ready
        case "status":
            let f = try WireFields(members, type, keys: ["state"])
            message = .status(GuestStatus(state: try f.string("state")))
        case "heartbeat":
            let f = try WireFields(members, type, keys: ["sequence", "time"])
            message = .heartbeat(
                GuestHeartbeat(
                    sequence: try f.integer("sequence"),
                    time: EpochMicroseconds(try f.integer("time"))))
        case "stepResult":
            let f = try WireFields(
                members, type, keys: ["index", "exitCode", "durationMs", "lastEventSequence"])
            message = .stepResult(
                StepResult(
                    index: try f.integer("index"),
                    exitCode: try f.integer("exitCode"),
                    durationMs: try f.integer("durationMs"),
                    lastEventSequence: try f.integer("lastEventSequence")))
        case "manifest":
            let f = try WireFields(
                members, type, keys: ["packages", "runtimeVersions", "setuidFiles"])
            message = .manifest(
                GuestManifest(
                    packages: try f.packages("packages", limit: GuestLimits.packages),
                    runtimeVersions: try f.entries(
                        "runtimeVersions", limit: GuestLimits.runtimeVersions),
                    setuidFiles: try f.setuidFiles(
                        "setuidFiles", limit: GuestLimits.setuidFiles)))
        case "agentExited":
            let f = try WireFields(members, type, keys: ["code", "signal"])
            message = .agentExited(
                AgentExited(code: try f.integer("code"), signal: try f.integer("signal")))
        case "permissionMode":
            let f = try WireFields(members, type, keys: ["mode"])
            message = .permissionMode(try f.choice("mode", AgentLiveMode.self))
        case "accessRequest":
            // `fullRoot` is optional; it is read only when present.
            let hasFullRoot = members["fullRoot"] != nil
            let keys: Set<String> = ["id", "kind", "target", "port", "reason"]
            let f = try WireFields(
                members, type, keys: hasFullRoot ? keys.union(["fullRoot"]) : keys)
            message = .accessRequest(
                GuestAccessRequest(
                    id: try f.string("id"), kind: try f.choice("kind", AccessRequestKind.self),
                    target: try f.string("target"), port: try f.integer("port"),
                    reason: try f.string("reason"),
                    fullRoot: try hasFullRoot ? f.bool("fullRoot") : false))
        case "flushed":
            let f = try WireFields(members, type, keys: ["token", "frozen", "synced"])
            message = .flushed(
                Flushed(
                    token: try f.string("token"), frozen: try f.integer("frozen"),
                    synced: try f.bool("synced")))
        case "contextListed":
            let f = try WireFields(members, type, keys: ["request", "status", "files"])
            message = .contextListed(
                ContextListed(
                    request: try f.integer("request"),
                    status: try f.choice("status", ContextStatus.self),
                    files: try f.contextListedFiles(
                        "files", limit: GuestLimits.contextListFiles)))
        case "contextData":
            let f = try WireFields(
                members, type, keys: ["request", "status", "size", "data", "truncated"])
            message = .contextData(
                ContextData(
                    request: try f.integer("request"),
                    status: try f.choice("status", ContextStatus.self),
                    size: try f.integer("size"),
                    data: try f.base64("data", limit: GuestLimits.contextDataBytes),
                    truncated: try f.bool("truncated")))
        case "containers":
            let f = try WireFields(members, type, keys: ["containers"])
            message = .containers(
                try f.containerRows("containers", limit: GuestLimits.containerRows))
        case "containerLog":
            let f = try WireFields(members, type, keys: ["id", "sequence", "data"])
            message = .containerLog(
                GuestContainerLog(
                    id: try f.string("id"), sequence: try f.integer("sequence"),
                    data: try f.base64("data", limit: GuestLimits.containerLogBytes)))
        case "sessionCleaned":
            let f = try WireFields(members, type, keys: ["foundFiles", "privilegeFault"])
            let fault = try f.string("privilegeFault")
            message = .sessionCleaned(
                SessionCleaned(
                    foundFiles: try f.strings(
                        "foundFiles", limit: GuestLimits.sessionFoundFiles),
                    privilegeFault: fault.isEmpty ? nil : fault))
        case "siftReport":
            let f = try WireFields(
                members, type, keys: ["rule", "calls", "bytesIn", "bytesOut", "linesLeftOut"])
            message = .siftReport(
                GuestSiftReport(
                    rule: try f.string("rule"), calls: try f.integer("calls"),
                    bytesIn: try f.integer("bytesIn"), bytesOut: try f.integer("bytesOut"),
                    linesLeftOut: try f.integer("linesLeftOut")))
        case "sshAgentRequest":
            let f = try WireFields(members, type, keys: ["id", "message"])
            message = .sshAgentRequest(
                GuestSSHAgentRequest(
                    id: try f.integer("id"),
                    message: try f.base64("message", limit: GuestLimits.sshAgentMessageBytes)))
        default:
            throw WireJSON.unknownType(type, context: context)
        }
        try message.validate()
        return message
    }

    /// The protocol number of a `hello`, read without the field check: `nil` unless `payload`
    /// is a JSON object of type `hello` whose `protocolNumber` is a whole number in
    /// `GuestLimits.protocolNumber`. The host checks it before anything else of the hello.
    public static func helloProtocolNumber(payload: [UInt8]) -> Int? {
        guard let parsed = try? WireJSON.message(payload, context: context),
            parsed.type == "hello"
        else { return nil }
        return helloProtocolNumber(parsed.members)
    }

    private static func helloProtocolNumber(_ members: [String: WireValue]) -> Int? {
        guard case .integer(let number)? = members["protocolNumber"],
            GuestLimits.protocolNumber.contains(number)
        else { return nil }
        return number
    }

    public func payload() throws(AviaryError) -> [UInt8] {
        try validate()
        var members: [String: JSONValue] = ["type": .string(typeName)]
        switch self {
        case .hello(let hello):
            members["protocolNumber"] = WireJSON.integer(hello.protocolNumber)
            members["guestVersion"] = .string(hello.guestVersion)
            members["os"] = .string(hello.os)
            members["bootTime"] = WireJSON.integer(Int(hello.bootTime))
            members["imageId"] = .string(hello.imageId)
            members["guestInstanceId"] = .string(hello.guestInstanceId)
            members["nextAnswer"] = WireJSON.integer(hello.nextAnswer)
        case .ready:
            break
        case .status(let status):
            members["state"] = .string(status.state)
        case .heartbeat(let beat):
            members["sequence"] = WireJSON.integer(beat.sequence)
            members["time"] = WireJSON.integer(Int(beat.time))
        case .stepResult(let result):
            members["index"] = WireJSON.integer(result.index)
            members["exitCode"] = WireJSON.integer(result.exitCode)
            members["durationMs"] = WireJSON.integer(result.durationMs)
            members["lastEventSequence"] = WireJSON.integer(result.lastEventSequence)
        case .manifest(let manifest):
            members["packages"] = WireJSON.packages(manifest.packages)
            members["runtimeVersions"] = WireJSON.entries(manifest.runtimeVersions)
            members["setuidFiles"] = WireJSON.setuidFiles(manifest.setuidFiles)
        case .agentExited(let exited):
            members["code"] = WireJSON.integer(exited.code)
            members["signal"] = WireJSON.integer(exited.signal)
        case .permissionMode(let mode):
            members["mode"] = .string(mode.rawValue)
        case .accessRequest(let request):
            members["id"] = .string(request.id)
            members["kind"] = .string(request.kind.rawValue)
            members["target"] = .string(request.target)
            members["port"] = WireJSON.integer(request.port)
            members["reason"] = .string(request.reason)
            if request.fullRoot { members["fullRoot"] = .bool(true) }
        case .flushed(let flushed):
            members["token"] = .string(flushed.token)
            members["frozen"] = WireJSON.integer(flushed.frozen)
            members["synced"] = .bool(flushed.synced)
        case .contextListed(let listed):
            members["request"] = WireJSON.integer(listed.request)
            members["status"] = .string(listed.status.rawValue)
            members["files"] = .array(
                listed.files.map {
                    .object(["name": .string($0.name), "size": WireJSON.integer($0.size)])
                })
        case .contextData(let answer):
            members["request"] = WireJSON.integer(answer.request)
            members["status"] = .string(answer.status.rawValue)
            members["size"] = WireJSON.integer(answer.size)
            members["data"] = .string(Data(answer.data).base64EncodedString())
            members["truncated"] = .bool(answer.truncated)
        case .sessionCleaned(let cleaned):
            members["foundFiles"] = .array(cleaned.foundFiles.map { .string($0) })
            members["privilegeFault"] = .string(cleaned.privilegeFault ?? "")
        case .containers(let rows):
            members["containers"] = .array(
                rows.map {
                    .object([
                        "id": .string($0.id), "name": .string($0.name), "image": .string($0.image),
                        "ports": .string($0.ports), "project": .string($0.project),
                        "state": .string($0.state.rawValue),
                        "exitCode": WireJSON.integer($0.exitCode),
                        "startedAt": WireJSON.integer($0.startedAt),
                    ])
                })
        case .containerLog(let log):
            members["id"] = .string(log.id)
            members["sequence"] = WireJSON.integer(log.sequence)
            members["data"] = .string(Data(log.data).base64EncodedString())
        case .sshAgentRequest(let request):
            members["id"] = WireJSON.integer(request.id)
            members["message"] = .string(Data(request.message).base64EncodedString())
        case .siftReport(let report):
            members["rule"] = .string(report.rule)
            members["calls"] = WireJSON.integer(report.calls)
            members["bytesIn"] = WireJSON.integer(report.bytesIn)
            members["bytesOut"] = WireJSON.integer(report.bytesOut)
            members["linesLeftOut"] = WireJSON.integer(report.linesLeftOut)
        }
        return try WireJSON.encode(.object(members))
    }

    /// Throws when a field breaks the schema or a limit of `GuestLimits`.
    public func validate() throws(AviaryError) {
        let check = WireCheck(context: "\(Self.context), \(typeName)")
        switch self {
        case .hello(let hello):
            try check.integer(hello.protocolNumber, "protocolNumber", GuestLimits.protocolNumber)
            try check.string(
                hello.guestVersion, "guestVersion", .visibleASCII, GuestLimits.versionBytes)
            try check.string(hello.os, "os", .singleLine, GuestLimits.osBytes)
            try check.integer(Int(hello.bootTime), "bootTime", 0...GuestLimits.maxSafeInteger)
            try check.string(
                hello.imageId, "imageId", .identifier, GuestLimits.identifierBytes,
                allowEmpty: true)
            try check.string(
                hello.guestInstanceId, "guestInstanceId", .identifier,
                GuestLimits.identifierBytes)
            try check.integer(hello.nextAnswer, "nextAnswer", 1...GuestLimits.maxSafeInteger)
        case .ready:
            break
        case .status(let status):
            try check.string(status.state, "state", .word, GuestLimits.stateBytes)
        case .heartbeat(let beat):
            try check.integer(beat.sequence, "sequence", 0...GuestLimits.maxSafeInteger)
            try check.integer(Int(beat.time), "time", 0...GuestLimits.maxSafeInteger)
        case .stepResult(let result):
            try check.integer(result.index, "index", GuestLimits.stepIndex)
            try check.integer(result.exitCode, "exitCode", GuestLimits.exitCode)
            try check.integer(result.durationMs, "durationMs", 0...GuestLimits.maxSafeInteger)
            try check.integer(
                result.lastEventSequence, "lastEventSequence", 0...GuestLimits.maxSafeInteger)
        case .manifest(let manifest):
            try check.count(manifest.packages.count, "packages", GuestLimits.packages)
            for package in manifest.packages {
                try check.package(package, "packages")
            }
            try check.count(
                manifest.runtimeVersions.count, "runtimeVersions", GuestLimits.runtimeVersions)
            for entry in manifest.runtimeVersions {
                try check.entry(entry, "runtimeVersions")
            }
            try check.count(manifest.setuidFiles.count, "setuidFiles", GuestLimits.setuidFiles)
            for file in manifest.setuidFiles {
                try check.setuidFile(file, "setuidFiles")
            }
        case .agentExited(let exited):
            try check.integer(exited.code, "code", GuestLimits.agentExitCode)
            try check.integer(exited.signal, "signal", GuestLimits.agentSignal)
        case .permissionMode:
            // The enum holds only known values.
            break
        case .accessRequest(let request):
            try check.string(request.id, "id", .identifier, GuestLimits.identifierBytes)
            try check.string(
                request.target, "target", .singleLine, GuestLimits.accessTargetBytes)
            try check.integer(request.port, "port", GuestLimits.accessPort)
            try check.string(
                request.reason, "reason", .singleLine, GuestLimits.accessReasonBytes,
                allowEmpty: true)
            if request.fullRoot, request.kind != .root {
                throw GuestWireError.message(
                    check.context, "\"fullRoot\" is set on a \(request.kind.rawValue) request")
            }
            // Protocol 11: a path request names a clean relative path and no port. A Desktop
            // run's request names an absolute folder; the daemon accepts
            // that shape only from a Desktop run and only inside its roots.
            if request.kind == .path {
                guard
                    AccessRequest.isValidPathTarget(request.target)
                        || AccessRequest.isValidDesktopFolderTarget(request.target)
                else {
                    throw GuestWireError.message(
                        check.context,
                        "a path request's \"target\" is not a clean relative or absolute path")
                }
                guard request.port == 0 else {
                    throw GuestWireError.message(check.context, "a path request has no port")
                }
            }
        case .flushed(let flushed):
            try check.string(
                flushed.token, "token", .identifier, GuestLimits.identifierBytes)
            try check.integer(flushed.frozen, "frozen", GuestLimits.frozen)
        case .contextListed(let listed):
            try check.contextListed(listed)
        case .contextData(let answer):
            try check.contextData(answer)
        case .sessionCleaned(let cleaned):
            try check.count(
                cleaned.foundFiles.count, "foundFiles", GuestLimits.sessionFoundFiles)
            for path in cleaned.foundFiles {
                try check.string(
                    path, "foundFiles", .cleanAbsolutePath, GuestLimits.sessionFoundFileBytes)
            }
            if let fault = cleaned.privilegeFault {
                try check.string(
                    fault, "privilegeFault", .singleLine, GuestLimits.privilegeFaultBytes)
            }
        case .containers(let rows):
            try check.count(rows.count, "containers", GuestLimits.containerRows)
            for row in rows {
                try check.containerRow(row)
            }
            // an id names one row; the list is keyed by it.
            guard Set(rows.map(\.id)).count == rows.count else {
                throw GuestWireError.message(check.context, "an id is in more than one row")
            }
        case .containerLog(let log):
            try check.containerId(log.id)
            try check.integer(log.sequence, "sequence", 0...GuestLimits.maxSafeInteger)
            guard (1...GuestLimits.containerLogBytes).contains(log.data.count) else {
                throw GuestWireError.message(
                    check.context,
                    "\"data\" is not 1 to \(GuestLimits.containerLogBytes) bytes")
            }
        case .siftReport(let report):
            try report.validate(check.context)
        case .sshAgentRequest(let request):
            try check.integer(request.id, "id", 1...GuestLimits.maxSafeInteger)
            try check.integer(
                request.message.count, "message bytes", 1...GuestLimits.sshAgentMessageBytes)
        }
    }
}

extension HostControlMessage: GuestWireMessage {
    static let context = "control, host to guest"

    public static func decode(payload: [UInt8]) throws(AviaryError) -> HostControlMessage {
        let (type, members) = try WireJSON.message(payload, context: context)
        let message: HostControlMessage
        switch type {
        case "configureBuild":
            let f = try WireFields(
                members, type, keys: ["buildId", "caCertificate", "environment"])
            message = .configureBuild(
                ConfigureBuild(
                    buildId: try f.string("buildId"),
                    caCertificate: try f.string("caCertificate"),
                    environment: try f.stringMap(
                        "environment", limit: GuestLimits.environmentEntries)))
        case "provisionStep":
            let f = try WireFields(members, type, keys: ["index", "name", "script", "timeoutMs"])
            message = .provisionStep(
                ProvisionStep(
                    index: try f.integer("index"),
                    name: try f.string("name"),
                    script: try f.string("script"),
                    timeoutMs: try f.integer("timeoutMs")))
        case "collectManifest":
            _ = try WireFields(members, type, keys: [])
            message = .collectManifest
        case "cleanImage":
            let f = try WireFields(members, type, keys: ["projectPath"])
            message = .cleanImage(CleanImage(projectPath: try f.string("projectPath")))
        case "poweroff":
            _ = try WireFields(members, type, keys: [])
            message = .poweroff
        case "configureRun":
            // Protocol 4: `volumes` is present only when the list is not empty.
            var keys: Set<String> = [
                "runId", "filesystemMode", "shareTag", "mountPath", "workspaceSubpath",
                "guestUser", "workingFolder", "environment", "argv", "caCertificate",
                "vmLocalFolders", "homeFiles", "persist",
            ]
            let hasVolumes = members["volumes"] != nil
            if hasVolumes { keys.insert("volumes") }
            // Protocol 5: `forwardPorts` is present only when the list is not empty.
            let hasForward = members["forwardPorts"] != nil
            if hasForward { keys.insert("forwardPorts") }
            // Protocol 6: `systemFiles` and `contextFiles` are present only when not empty.
            let hasSystem = members["systemFiles"] != nil
            if hasSystem { keys.insert("systemFiles") }
            let hasContext = members["contextFiles"] != nil
            if hasContext { keys.insert("contextFiles") }
            // Protocol 11: `protectedPaths` is present only when not empty.
            let hasSSH = members["ssh"] != nil
            if hasSSH { keys.insert("ssh") }
            let hasProtected = members["protectedPaths"] != nil
            if hasProtected { keys.insert("protectedPaths") }
            let hasRoots = members["directRoots"] != nil
            if hasRoots { keys.insert("directRoots") }
            // Protocol 14: `containersOff` is present only when true.
            let hasContainersOff = members["containersOff"] != nil
            if hasContainersOff { keys.insert("containersOff") }
            // Protocol 17: `sshAgent` is present only when true.
            let hasSSHAgent = members["sshAgent"] != nil
            if hasSSHAgent { keys.insert("sshAgent") }
            // Protocol 19: `agentForm` is present only when not empty.
            let hasAgentForm = members["agentForm"] != nil
            if hasAgentForm { keys.insert("agentForm") }
            let f = try WireFields(members, type, keys: keys)
            if hasContainersOff, try !f.bool("containersOff") {
                throw GuestWireError.message(
                    type, "\"containersOff\" is false; leave it out instead")
            }
            if hasSSHAgent, try !f.bool("sshAgent") {
                throw GuestWireError.message(
                    type, "\"sshAgent\" is false; leave it out instead")
            }
            let agentForm =
                hasAgentForm
                ? try f.base64("agentForm", limit: GuestLimits.agentFormBytes) : []
            if hasAgentForm && agentForm.isEmpty {
                throw GuestWireError.message(type, "\"agentForm\" is present but empty")
            }
            let directRoots =
                hasRoots ? try f.directRoots("directRoots", limit: ConfigureRun.maxDirectRoots) : []
            if hasRoots && directRoots.isEmpty {
                throw GuestWireError.message(type, "\"directRoots\" is present but empty")
            }
            let protectedPaths =
                hasProtected
                ? try f.strings("protectedPaths", limit: ConfigureRun.maxProtectedPaths) : []
            if hasProtected && protectedPaths.isEmpty {
                throw GuestWireError.message(type, "\"protectedPaths\" is present but empty")
            }
            let systemFiles =
                hasSystem ? try f.systemFiles("systemFiles", limit: GuestLimits.systemFiles) : []
            if hasSystem && systemFiles.isEmpty {
                throw GuestWireError.message(type, "\"systemFiles\" is present but empty")
            }
            let contextFiles =
                hasContext
                ? try f.contextFiles("contextFiles", limit: GuestLimits.contextFiles) : []
            if hasContext && contextFiles.isEmpty {
                throw GuestWireError.message(type, "\"contextFiles\" is present but empty")
            }
            let volumes = hasVolumes ? try f.volumes("volumes", limit: ConfigureRun.maxVolumes) : []
            if hasVolumes && volumes.isEmpty {
                throw GuestWireError.message(type, "\"volumes\" is present but empty")
            }
            let forwardPorts =
                hasForward
                ? try f.integers("forwardPorts", limit: ConfigureRun.maxForwardPorts) : []
            if hasForward && forwardPorts.isEmpty {
                throw GuestWireError.message(type, "\"forwardPorts\" is present but empty")
            }
            let user = try f.object("guestUser", keys: ["name", "uid", "gid", "home"])
            var ssh: ConfigureRunSSH?
            if hasSSH {
                let g = try f.object("ssh", keys: ["authorizedKey"])
                ssh = ConfigureRunSSH(authorizedKey: try g.string("authorizedKey"))
            }
            message = .configureRun(
                ConfigureRun(
                    runId: try f.string("runId"),
                    filesystemMode: try f.choice("filesystemMode", RunFilesystemMode.self),
                    shareTag: try f.string("shareTag"),
                    mountPath: try f.string("mountPath"),
                    workspaceSubpath: try f.string("workspaceSubpath"),
                    guestUser: RunGuestUser(
                        name: try user.string("name"), uid: try user.integer("uid"),
                        gid: try user.integer("gid"), home: try user.string("home")),
                    workingFolder: try f.string("workingFolder"),
                    environment: try f.stringMap(
                        "environment", limit: GuestLimits.environmentEntries),
                    argv: try f.strings("argv", limit: GuestLimits.argvEntries),
                    caCertificate: try f.string("caCertificate"),
                    vmLocalFolders: try f.strings(
                        "vmLocalFolders", limit: GuestLimits.vmLocalFolders),
                    homeFiles: try f.homeFiles("homeFiles", limit: GuestLimits.homeFiles),
                    persist: try f.strings("persist", limit: BulkLimits.persistEntries),
                    volumes: volumes, forwardPorts: forwardPorts, systemFiles: systemFiles,
                    contextFiles: contextFiles, protectedPaths: protectedPaths, ssh: ssh,
                    directRoots: directRoots, containersOff: hasContainersOff,
                    sshAgent: hasSSHAgent, agentForm: agentForm))
        case "startAgent":
            let f = try WireFields(
                members, type, keys: ["columns", "rows", "term", "stdin", "stdout", "stderr"])
            message = .startAgent(
                StartAgent(
                    columns: try f.integer("columns"), rows: try f.integer("rows"),
                    term: try f.string("term"),
                    stdin: try f.choice("stdin", AgentStream.self),
                    stdout: try f.choice("stdout", AgentStream.self),
                    stderr: try f.choice("stderr", AgentStream.self)))
        case "signal":
            let f = try WireFields(members, type, keys: ["name"])
            message = .signal(try f.choice("name", RunSignal.self))
        case "flush":
            let f = try WireFields(members, type, keys: ["token"])
            message = .flush(Flush(token: try f.string("token")))
        case "contextList":
            let f = try WireFields(members, type, keys: ["request", "entry"])
            message = .contextList(
                ContextList(request: try f.integer("request"), entry: try f.string("entry")))
        case "contextRead":
            let f = try WireFields(members, type, keys: ["request", "entry", "index"])
            message = .contextRead(
                ContextRead(
                    request: try f.integer("request"), entry: try f.string("entry"),
                    index: try f.integer("index")))
        case "configureSession":
            let f = try WireFields(
                members, type, keys: ["mountPath", "caCertificate", "idleSeconds"])
            message = .configureSession(
                ConfigureSession(
                    mountPath: try f.string("mountPath"),
                    caCertificate: try f.string("caCertificate"),
                    idleSeconds: try f.integer("idleSeconds")))
        case "sshAgentReply":
            let hasMessage = members["message"] != nil
            let f = try WireFields(members, type, keys: hasMessage ? ["id", "message"] : ["id"])
            message = .sshAgentReply(
                GuestSSHAgentReply(
                    id: try f.integer("id"),
                    message: try hasMessage
                        ? f.base64("message", limit: GuestLimits.sshAgentMessageBytes) : nil))
        case "accessAnswer":
            // `grant` is optional; it is read only when present.
            let hasGrant = members["grant"] != nil
            let f = try WireFields(
                members, type, keys: hasGrant ? ["id", "allowed", "grant"] : ["id", "allowed"])
            let grant = try hasGrant ? f.choice("grant", GuestAccessGrant.self) : nil
            message = .accessAnswer(
                GuestAccessAnswer(
                    id: try f.string("id"), allowed: try f.bool("allowed"), grant: grant))
        case "containerWatch":
            let f = try WireFields(members, type, keys: ["on"])
            message = .containerWatch(try f.bool("on"))
        case "containerLogWatch":
            let f = try WireFields(members, type, keys: ["id", "on"])
            message = .containerLogWatch(
                GuestContainerLogWatch(id: try f.string("id"), on: try f.bool("on")))
        case "containerAction":
            let f = try WireFields(members, type, keys: ["id", "action"])
            message = .containerAction(
                GuestContainerAction(
                    id: try f.string("id"),
                    action: try f.choice("action", GuestContainerActionKind.self)))
        default:
            throw WireJSON.unknownType(type, context: context)
        }
        try message.validate()
        return message
    }

    public func payload() throws(AviaryError) -> [UInt8] {
        try validate()
        var members: [String: JSONValue] = ["type": .string(typeName)]
        switch self {
        case .configureBuild(let build):
            members["buildId"] = .string(build.buildId)
            members["caCertificate"] = .string(build.caCertificate)
            members["environment"] = .object(build.environment.mapValues { .string($0) })
        case .provisionStep(let step):
            members["index"] = WireJSON.integer(step.index)
            members["name"] = .string(step.name)
            members["script"] = .string(step.script)
            members["timeoutMs"] = WireJSON.integer(step.timeoutMs)
        case .collectManifest, .poweroff:
            break
        case .cleanImage(let clean):
            members["projectPath"] = .string(clean.projectPath)
        case .configureRun(let run):
            members["runId"] = .string(run.runId)
            members["filesystemMode"] = .string(run.filesystemMode.rawValue)
            members["shareTag"] = .string(run.shareTag)
            members["mountPath"] = .string(run.mountPath)
            members["workspaceSubpath"] = .string(run.workspaceSubpath)
            members["guestUser"] = .object([
                "name": .string(run.guestUser.name), "uid": WireJSON.integer(run.guestUser.uid),
                "gid": WireJSON.integer(run.guestUser.gid), "home": .string(run.guestUser.home),
            ])
            members["workingFolder"] = .string(run.workingFolder)
            members["environment"] = .object(run.environment.mapValues { .string($0) })
            members["argv"] = .array(run.argv.map { .string($0) })
            members["caCertificate"] = .string(run.caCertificate)
            members["vmLocalFolders"] = .array(run.vmLocalFolders.map { .string($0) })
            members["persist"] = .array(run.persist.map { .string($0) })
            if !run.volumes.isEmpty {
                members["volumes"] = .array(
                    run.volumes.map {
                        .object([
                            "subpath": .string($0.subpath),
                            "mountPath": .string($0.mountPath),
                        ])
                    })
            }
            if !run.forwardPorts.isEmpty {
                members["forwardPorts"] = .array(run.forwardPorts.map { WireJSON.integer($0) })
            }
            if !run.systemFiles.isEmpty {
                members["systemFiles"] = .array(
                    run.systemFiles.map {
                        .object([
                            "path": .string($0.path), "mode": .string($0.mode),
                            "data": .string(Data($0.data).base64EncodedString()),
                        ])
                    })
            }
            if let ssh = run.ssh {
                members["ssh"] = .object(["authorizedKey": .string(ssh.authorizedKey)])
            }
            if run.containersOff {
                members["containersOff"] = .bool(true)
            }
            if run.sshAgent {
                members["sshAgent"] = .bool(true)
            }
            if !run.agentForm.isEmpty {
                members["agentForm"] = .string(Data(run.agentForm).base64EncodedString())
            }
            if !run.directRoots.isEmpty {
                members["directRoots"] = .array(
                    run.directRoots.map {
                        var object: [String: JSONValue] = [
                            "subpath": .string($0.subpath),
                            "mountPath": .string($0.mountPath),
                        ]
                        if let writable = $0.writable, !writable.isEmpty {
                            object["writable"] = .array(writable.map { .string($0) })
                        }
                        return .object(object)
                    })
            }
            if !run.protectedPaths.isEmpty {
                members["protectedPaths"] = .array(run.protectedPaths.map { .string($0) })
            }
            if !run.contextFiles.isEmpty {
                members["contextFiles"] = .array(
                    run.contextFiles.map {
                        .object([
                            "id": .string($0.id), "base": .string($0.base.rawValue),
                            "path": .string($0.path), "folder": .bool($0.folder),
                        ])
                    })
            }
            members["homeFiles"] = .array(
                run.homeFiles.map {
                    .object([
                        "path": .string($0.path), "mode": .string($0.mode),
                        "data": .string(Data($0.data).base64EncodedString()),
                    ])
                })
        case .startAgent(let start):
            members["columns"] = WireJSON.integer(start.columns)
            members["rows"] = WireJSON.integer(start.rows)
            members["term"] = .string(start.term)
            members["stdin"] = .string(start.stdin.rawValue)
            members["stdout"] = .string(start.stdout.rawValue)
            members["stderr"] = .string(start.stderr.rawValue)
        case .signal(let signal):
            members["name"] = .string(signal.rawValue)
        case .flush(let flush):
            members["token"] = .string(flush.token)
        case .contextList(let list):
            members["request"] = WireJSON.integer(list.request)
            members["entry"] = .string(list.entry)
        case .contextRead(let read):
            members["request"] = WireJSON.integer(read.request)
            members["entry"] = .string(read.entry)
            members["index"] = WireJSON.integer(read.index)
        case .configureSession(let session):
            members["mountPath"] = .string(session.mountPath)
            members["caCertificate"] = .string(session.caCertificate)
            members["idleSeconds"] = WireJSON.integer(session.idleSeconds)
        case .accessAnswer(let answer):
            members["id"] = .string(answer.id)
            members["allowed"] = .bool(answer.allowed)
            if let grant = answer.grant { members["grant"] = .string(grant.rawValue) }
        case .containerWatch(let on):
            members["on"] = .bool(on)
        case .containerLogWatch(let watch):
            members["id"] = .string(watch.id)
            members["on"] = .bool(watch.on)
        case .sshAgentReply(let reply):
            members["id"] = WireJSON.integer(reply.id)
            if let message = reply.message {
                members["message"] = .string(Data(message).base64EncodedString())
            }
        case .containerAction(let action):
            members["id"] = .string(action.id)
            members["action"] = .string(action.action.rawValue)
        }
        return try WireJSON.encode(.object(members))
    }

    /// Throws when a field breaks the schema or a limit of `GuestLimits`.
    public func validate() throws(AviaryError) {
        let check = WireCheck(context: "\(Self.context), \(typeName)")
        switch self {
        case .configureBuild(let build):
            try check.string(build.buildId, "buildId", .identifier, GuestLimits.identifierBytes)
            try check.string(
                build.caCertificate, "caCertificate", .noNUL, GuestLimits.caCertificateBytes,
                allowEmpty: true)
            try check.count(
                build.environment.count, "environment", GuestLimits.environmentEntries)
            for (name, value) in build.environment {
                try check.string(
                    name, "environment", .environmentName, GuestLimits.environmentNameBytes)
                try check.string(
                    value, "environment", .noNUL, GuestLimits.environmentValueBytes,
                    allowEmpty: true)
            }
        case .provisionStep(let step):
            try check.integer(step.index, "index", GuestLimits.stepIndex)
            try check.string(step.name, "name", .singleLine, GuestLimits.stepNameBytes)
            try check.string(
                step.script, "script", .noNUL, GuestLimits.scriptBytes, allowEmpty: true)
            try check.integer(step.timeoutMs, "timeoutMs", GuestLimits.timeoutMs)
        case .collectManifest, .poweroff:
            break
        case .cleanImage(let clean):
            try check.string(
                clean.projectPath, "projectPath", .absolutePath, GuestLimits.pathBytes,
                allowEmpty: true)
        case .configureRun(let run):
            try check.configureRun(run)
        case .startAgent(let start):
            try check.integer(start.columns, "columns", GuestLimits.terminalDimension)
            try check.integer(start.rows, "rows", GuestLimits.terminalDimension)
            try check.string(start.term, "term", .identifier, GuestLimits.termBytes)
        case .signal:
            break
        case .flush(let flush):
            try check.string(flush.token, "token", .identifier, GuestLimits.identifierBytes)
        case .contextList(let list):
            try check.integer(list.request, "request", 0...GuestLimits.maxSafeInteger)
            try check.string(list.entry, "entry", .contextId, GuestLimits.contextIdBytes)
        case .contextRead(let read):
            try check.integer(read.request, "request", 0...GuestLimits.maxSafeInteger)
            try check.string(read.entry, "entry", .contextId, GuestLimits.contextIdBytes)
            try check.integer(read.index, "index", GuestLimits.contextIndex)
        case .configureSession(let session):
            try check.string(
                session.mountPath, "mountPath", .cleanAbsolutePath, GuestLimits.pathBytes)
            try check.string(
                session.caCertificate, "caCertificate", .noNUL, GuestLimits.caCertificateBytes,
                allowEmpty: true)
            try check.integer(
                session.idleSeconds, "idleSeconds", GuestLimits.sessionIdleSeconds)
            for root in ConfigureRun.refusedMountRoots + ConfigureSession.sessionRefusedMountRoots
            where ConfigureRun.overlaps(session.mountPath, root) {
                throw GuestWireError.message(check.context, "\"mountPath\" overlaps \(root)")
            }
        case .accessAnswer(let answer):
            try check.string(answer.id, "id", .identifier, GuestLimits.identifierBytes)
            if answer.grant != nil, !answer.allowed {
                throw GuestWireError.message(check.context, "\"grant\" is set on a denied answer")
            }
        case .containerWatch:
            break
        case .containerLogWatch(let watch):
            try check.containerId(watch.id)
        case .containerAction(let action):
            try check.containerId(action.id)
        case .sshAgentReply(let reply):
            try check.integer(reply.id, "id", 1...GuestLimits.maxSafeInteger)
            if let message = reply.message {
                try check.integer(
                    message.count, "message bytes", 1...GuestLimits.sshAgentMessageBytes)
            }
        }
    }
}

// MARK: Strict JSON

/// A JSON value as the guest protocol reads it: numbers are whole numbers within
/// `GuestLimits.maxSafeInteger`.
enum WireValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case integer(Int)
    case string(String)
    case array([WireValue])
    case object([String: WireValue])

    var kind: String {
        switch self {
        case .null: "null"
        case .bool: "a boolean"
        case .integer: "a number"
        case .string: "a string"
        case .array: "a list"
        case .object: "an object"
        }
    }
}

/// Reading and writing the JSON of one message.
enum WireJSON {
    /// The `type` and the other members of one message object.
    static func message(
        _ payload: [UInt8],
        context: String
    ) throws(AviaryError) -> (type: String, members: [String: WireValue]) {
        var parser = WireJSONParser(payload, context: context)
        let value = try parser.parseDocument()
        guard case .object(var members) = value else {
            throw GuestWireError.message(context, "the message is \(value.kind), not an object")
        }
        guard let typeValue = members.removeValue(forKey: "type") else {
            throw GuestWireError.message(context, "the message has no \"type\"")
        }
        guard case .string(let type) = typeValue else {
            throw GuestWireError.message(context, "\"type\" is \(typeValue.kind), not a string")
        }
        return (type, members)
    }

    static func unknownType(_ type: String, context: String) -> AviaryError {
        GuestWireError.message(context, "unknown message type \(quoted(type))")
    }

    static func integer(_ value: Int) -> JSONValue {
        // Validation keeps every integer within 2^53 - 1, which a double holds exactly.
        .number(Double(value))
    }

    static func entries(_ entries: [ManifestEntry]) -> JSONValue {
        .array(entries.map { .object(["name": .string($0.name), "version": .string($0.version)]) })
    }

    static func packages(_ packages: [ManifestPackage]) -> JSONValue {
        .array(
            packages.map {
                .object([
                    "name": .string($0.name), "version": .string($0.version),
                    "architecture": .string($0.architecture),
                ])
            })
    }

    static func setuidFiles(_ files: [ManifestSetuidFile]) -> JSONValue {
        .array(files.map { .object(["path": .string($0.path), "mode": .string($0.mode)]) })
    }

    static func encode(_ value: JSONValue) throws(AviaryError) -> [UInt8] {
        [UInt8](try CanonicalJSON.encode(value))
    }

    /// A short, escaped form of text that came from the peer, for an error message.
    static func quoted(_ text: String) -> String {
        let limit = 64
        let short = text.unicodeScalars.count > limit
        var prefix = ""
        prefix.unicodeScalars.append(contentsOf: text.unicodeScalars.prefix(limit))
        return prefix.debugDescription + (short ? "..." : "")
    }
}

/// A strict JSON parser (RFC 8259) for one message.
///
/// It refuses what the standard leaves to the reader, so the Swift and Go sides cannot read the
/// same bytes differently: duplicate member names, invalid UTF-8, unpaired surrogate escapes,
/// fractions and exponents, integers beyond 2^53 - 1, nesting beyond `GuestLimits.jsonDepth`,
/// more than `GuestLimits.jsonValues` values, and anything after the value.
struct WireJSONParser {
    private let bytes: [UInt8]
    private let context: String
    private var index = 0
    private var valueCount = 0

    init(_ bytes: [UInt8], context: String) {
        self.bytes = bytes
        self.context = context
    }

    mutating func parseDocument() throws(AviaryError) -> WireValue {
        let value = try parseValue(depth: 1)
        skipWhitespace()
        guard index == bytes.count else { throw fail("data after the message") }
        return value
    }

    private func fail(_ detail: String) -> AviaryError {
        GuestWireError.message(context, "\(detail) at byte \(index)")
    }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            default: return
            }
        }
    }

    private mutating func parseValue(depth: Int) throws(AviaryError) -> WireValue {
        skipWhitespace()
        valueCount += 1
        guard valueCount <= GuestLimits.jsonValues else { throw fail("too many values") }
        guard index < bytes.count else { throw fail("the message ends early") }
        switch bytes[index] {
        case UInt8(ascii: "{"):
            return try parseObject(depth: depth)
        case UInt8(ascii: "["):
            return try parseArray(depth: depth)
        case UInt8(ascii: "\""):
            return .string(try parseString())
        case UInt8(ascii: "t"):
            try parseLiteral("true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try parseLiteral("false")
            return .bool(false)
        case UInt8(ascii: "n"):
            try parseLiteral("null")
            return .null
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            return .integer(try parseInteger())
        default:
            throw fail("unexpected character")
        }
    }

    private mutating func parseLiteral(_ word: StaticString) throws(AviaryError) {
        let expected = word.withUTF8Buffer { Array($0) }
        guard bytes.count - index >= expected.count,
            bytes[index..<index + expected.count].elementsEqual(expected)
        else { throw fail("unexpected character") }
        index += expected.count
    }

    private mutating func parseObject(depth: Int) throws(AviaryError) -> WireValue {
        guard depth <= GuestLimits.jsonDepth else { throw fail("nesting too deep") }
        index += 1
        var members: [String: WireValue] = [:]
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
            index += 1
            return .object(members)
        }
        while true {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else {
                throw fail("expected a member name")
            }
            let name = try parseString()
            skipWhitespace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else {
                throw fail("expected \":\"")
            }
            index += 1
            let value = try parseValue(depth: depth + 1)
            guard members[name] == nil else {
                throw fail("duplicate member \(WireJSON.quoted(name))")
            }
            members[name] = value
            skipWhitespace()
            guard index < bytes.count else { throw fail("the message ends early") }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
                continue
            }
            guard bytes[index] == UInt8(ascii: "}") else { throw fail("expected \",\" or \"}\"") }
            index += 1
            return .object(members)
        }
    }

    private mutating func parseArray(depth: Int) throws(AviaryError) -> WireValue {
        guard depth <= GuestLimits.jsonDepth else { throw fail("nesting too deep") }
        index += 1
        var elements: [WireValue] = []
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
            index += 1
            return .array(elements)
        }
        while true {
            elements.append(try parseValue(depth: depth + 1))
            skipWhitespace()
            guard index < bytes.count else { throw fail("the message ends early") }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
                continue
            }
            guard bytes[index] == UInt8(ascii: "]") else { throw fail("expected \",\" or \"]\"") }
            index += 1
            return .array(elements)
        }
    }

    /// A whole number: an optional minus, then `0` or a digit sequence without a leading zero.
    private mutating func parseInteger() throws(AviaryError) -> Int {
        let start = index
        var negative = false
        if bytes[index] == UInt8(ascii: "-") {
            negative = true
            index += 1
        }
        let digitsStart = index
        while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
            index += 1
        }
        let digitCount = index - digitsStart
        guard digitCount > 0 else { throw fail("a number without digits") }
        if digitCount > 1 && bytes[digitsStart] == UInt8(ascii: "0") {
            throw fail("a number with a leading zero")
        }
        if index < bytes.count,
            [UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E")].contains(bytes[index])
        {
            throw fail("only whole numbers without an exponent are accepted")
        }
        // 2^53 - 1 has 16 digits; more cannot be in range and could overflow.
        guard digitCount <= 16 else { throw outOfRange(start) }
        var magnitude = 0
        for byte in bytes[digitsStart..<index] {
            magnitude = magnitude * 10 + Int(byte - UInt8(ascii: "0"))
        }
        guard magnitude <= GuestLimits.maxSafeInteger else { throw outOfRange(start) }
        return negative ? -magnitude : magnitude
    }

    private func outOfRange(_ start: Int) -> AviaryError {
        GuestWireError.message(context, "a number beyond 2^53 - 1 at byte \(start)")
    }

    private mutating func parseString() throws(AviaryError) -> String {
        index += 1
        var out: [UInt8] = []
        while true {
            guard index < bytes.count else { throw fail("a string without its closing quote") }
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "\""):
                index += 1
                guard let text = String(validating: out, as: UTF8.self) else {
                    throw fail("a string that is not valid UTF-8")
                }
                return text
            case UInt8(ascii: "\\"):
                index += 1
                try parseEscape(into: &out)
            case 0x00..<0x20:
                throw fail("a control character inside a string")
            default:
                out.append(byte)
                index += 1
            }
        }
    }

    private mutating func parseEscape(into out: inout [UInt8]) throws(AviaryError) {
        guard index < bytes.count else { throw fail("a string without its closing quote") }
        let byte = bytes[index]
        index += 1
        switch byte {
        case UInt8(ascii: "\""): out.append(0x22)
        case UInt8(ascii: "\\"): out.append(0x5C)
        case UInt8(ascii: "/"): out.append(0x2F)
        case UInt8(ascii: "b"): out.append(0x08)
        case UInt8(ascii: "f"): out.append(0x0C)
        case UInt8(ascii: "n"): out.append(0x0A)
        case UInt8(ascii: "r"): out.append(0x0D)
        case UInt8(ascii: "t"): out.append(0x09)
        case UInt8(ascii: "u"):
            var value = UInt32(try parseHex4())
            if (0xD800...0xDBFF).contains(value) {
                guard bytes.count - index >= 2, bytes[index] == UInt8(ascii: "\\"),
                    bytes[index + 1] == UInt8(ascii: "u")
                else { throw fail("an unpaired surrogate escape") }
                index += 2
                let low = UInt32(try parseHex4())
                guard (0xDC00...0xDFFF).contains(low) else {
                    throw fail("an unpaired surrogate escape")
                }
                value = 0x10000 + ((value - 0xD800) << 10) + (low - 0xDC00)
            } else if (0xDC00...0xDFFF).contains(value) {
                throw fail("an unpaired surrogate escape")
            }
            guard let scalar = Unicode.Scalar(value) else { throw fail("an invalid escape") }
            out.append(contentsOf: Array(String(Character(scalar)).utf8))
        default:
            throw fail("an invalid escape")
        }
    }

    private mutating func parseHex4() throws(AviaryError) -> UInt16 {
        guard bytes.count - index >= 4 else { throw fail("an invalid escape") }
        var value: UInt16 = 0
        for _ in 0..<4 {
            let byte = bytes[index]
            let digit: UInt8
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = byte - UInt8(ascii: "A") + 10
            default: throw fail("an invalid escape")
            }
            value = value << 4 | UInt16(digit)
            index += 1
        }
        return value
    }
}

/// The members of one message, read with the exact set of names it must have.
struct WireFields {
    private let members: [String: WireValue]
    private let context: String

    /// Throws when a member is missing or not in `keys`. The `type` member is already removed.
    init(
        _ members: [String: WireValue],
        _ type: String,
        keys: Set<String>
    ) throws(AviaryError) {
        self.members = members
        self.context = type
        for name in members.keys.sorted() where !keys.contains(name) {
            throw GuestWireError.message(type, "unknown field \(WireJSON.quoted(name))")
        }
        for name in keys.sorted() where members[name] == nil {
            throw GuestWireError.message(type, "missing field \"\(name)\"")
        }
    }

    private func value(_ key: String) -> WireValue {
        members[key] ?? .null
    }

    private func wrongKind(_ key: String, _ value: WireValue, _ expected: String) -> AviaryError {
        GuestWireError.message(context, "\"\(key)\" is \(value.kind), not \(expected)")
    }

    func string(_ key: String) throws(AviaryError) -> String {
        let value = value(key)
        guard case .string(let text) = value else { throw wrongKind(key, value, "a string") }
        return text
    }

    func integer(_ key: String) throws(AviaryError) -> Int {
        let value = value(key)
        guard case .integer(let number) = value else { throw wrongKind(key, value, "a number") }
        return number
    }

    func bool(_ key: String) throws(AviaryError) -> Bool {
        let value = value(key)
        guard case .bool(let flag) = value else { throw wrongKind(key, value, "a boolean") }
        return flag
    }

    func array(_ key: String, limit: Int) throws(AviaryError) -> [WireValue] {
        let value = value(key)
        guard case .array(let elements) = value else { throw wrongKind(key, value, "a list") }
        guard elements.count <= limit else {
            throw GuestWireError.message(context, "\"\(key)\" has more than \(limit) entries")
        }
        return elements
    }

    /// The objects of a list, each read with the exact set of names it must have.
    private func objects(_ key: String, limit: Int, keys: Set<String>) throws(AviaryError)
        -> [WireFields]
    {
        var result: [WireFields] = []
        for element in try array(key, limit: limit) {
            guard case .object(let members) = element else {
                throw wrongKind(key, element, "a list of objects")
            }
            result.append(try WireFields(members, "\(context) \(key)", keys: keys))
        }
        return result
    }

    func packages(_ key: String, limit: Int) throws(AviaryError) -> [ManifestPackage] {
        var result: [ManifestPackage] = []
        for f in try objects(key, limit: limit, keys: ["name", "version", "architecture"]) {
            result.append(
                ManifestPackage(
                    name: try f.string("name"), version: try f.string("version"),
                    architecture: try f.string("architecture")))
        }
        return result
    }

    func setuidFiles(_ key: String, limit: Int) throws(AviaryError) -> [ManifestSetuidFile] {
        var result: [ManifestSetuidFile] = []
        for f in try objects(key, limit: limit, keys: ["path", "mode"]) {
            result.append(
                ManifestSetuidFile(path: try f.string("path"), mode: try f.string("mode")))
        }
        return result
    }

    func entries(_ key: String, limit: Int) throws(AviaryError) -> [ManifestEntry] {
        var result: [ManifestEntry] = []
        for f in try objects(key, limit: limit, keys: ["name", "version"]) {
            result.append(
                ManifestEntry(name: try f.string("name"), version: try f.string("version")))
        }
        return result
    }

    /// A nested object, read with the exact set of names it must have.
    func object(_ key: String, keys: Set<String>) throws(AviaryError) -> WireFields {
        let value = value(key)
        guard case .object(let members) = value else { throw wrongKind(key, value, "an object") }
        return try WireFields(members, "\(context) \(key)", keys: keys)
    }

    /// A string that must be one of the cases of `type`.
    func choice<T: RawRepresentable & CaseIterable>(
        _ key: String, _ type: T.Type
    ) throws(AviaryError) -> T where T.RawValue == String {
        let text = try string(key)
        guard let choice = T(rawValue: text) else {
            let names = T.allCases.map(\.rawValue).joined(separator: ", ")
            throw GuestWireError.message(
                context, "\"\(key)\" is \(WireJSON.quoted(text)), not one of \(names)")
        }
        return choice
    }

    func strings(_ key: String, limit: Int) throws(AviaryError) -> [String] {
        var result: [String] = []
        for element in try array(key, limit: limit) {
            guard case .string(let text) = element else {
                throw wrongKind(key, element, "a list of strings")
            }
            result.append(text)
        }
        return result
    }

    func integers(_ key: String, limit: Int) throws(AviaryError) -> [Int] {
        var result: [Int] = []
        for element in try array(key, limit: limit) {
            guard case .integer(let number) = element else {
                throw wrongKind(key, element, "a list of numbers")
            }
            result.append(number)
        }
        return result
    }

    func directRoots(_ key: String, limit: Int) throws(AviaryError) -> [DirectRootMount] {
        var result: [DirectRootMount] = []
        for element in try array(key, limit: limit) {
            guard case .object(let members) = element else {
                throw wrongKind(key, element, "a list of objects")
            }
            // `writable` is present only when not empty.
            var keys: Set<String> = ["subpath", "mountPath"]
            if members["writable"] != nil { keys.insert("writable") }
            let f = try WireFields(members, "\(context) \(key)", keys: keys)
            let writable =
                members["writable"] != nil
                ? try f.strings("writable", limit: DirectRootMount.maxWritable) : nil
            if let writable, writable.isEmpty {
                throw GuestWireError.message(context, "\"writable\" is present but empty")
            }
            result.append(
                DirectRootMount(
                    subpath: try f.string("subpath"), mountPath: try f.string("mountPath"),
                    writable: writable))
        }
        return result
    }

    func volumes(_ key: String, limit: Int) throws(AviaryError) -> [RunVolume] {
        var result: [RunVolume] = []
        for f in try objects(key, limit: limit, keys: ["subpath", "mountPath"]) {
            result.append(
                RunVolume(subpath: try f.string("subpath"), mountPath: try f.string("mountPath")))
        }
        return result
    }

    func homeFiles(_ key: String, limit: Int) throws(AviaryError) -> [RunHomeFile] {
        var result: [RunHomeFile] = []
        for f in try objects(key, limit: limit, keys: ["path", "mode", "data"]) {
            result.append(
                RunHomeFile(
                    path: try f.string("path"), mode: try f.string("mode"),
                    data: try f.base64("data")))
        }
        return result
    }

    func systemFiles(_ key: String, limit: Int) throws(AviaryError) -> [RunSystemFile] {
        var result: [RunSystemFile] = []
        for f in try objects(key, limit: limit, keys: ["path", "mode", "data"]) {
            result.append(
                RunSystemFile(
                    path: try f.string("path"), mode: try f.string("mode"),
                    data: try f.base64("data", limit: GuestLimits.systemFilesBytes)))
        }
        return result
    }

    func contextFiles(_ key: String, limit: Int) throws(AviaryError) -> [RunContextFile] {
        var result: [RunContextFile] = []
        for f in try objects(key, limit: limit, keys: ["id", "base", "path", "folder"]) {
            result.append(
                RunContextFile(
                    id: try f.string("id"), base: try f.choice("base", RunContextBase.self),
                    path: try f.string("path"), folder: try f.bool("folder")))
        }
        return result
    }

    func contextListedFiles(_ key: String, limit: Int) throws(AviaryError)
        -> [ContextListedFile]
    {
        var result: [ContextListedFile] = []
        for f in try objects(key, limit: limit, keys: ["name", "size"]) {
            result.append(
                ContextListedFile(name: try f.string("name"), size: try f.integer("size")))
        }
        return result
    }

    func containerRows(_ key: String, limit: Int) throws(AviaryError) -> [GuestContainerRow] {
        var result: [GuestContainerRow] = []
        let keys: Set<String> = [
            "id", "name", "image", "ports", "project", "state", "exitCode", "startedAt",
        ]
        for f in try objects(key, limit: limit, keys: keys) {
            result.append(
                GuestContainerRow(
                    id: try f.string("id"), name: try f.string("name"),
                    image: try f.string("image"), ports: try f.string("ports"),
                    project: try f.string("project"),
                    state: try f.choice("state", GuestContainerState.self),
                    exitCode: try f.integer("exitCode"), startedAt: try f.integer("startedAt")))
        }
        return result
    }

    /// `base64(key)` that refuses, before decoding, a text longer than `limit` bytes take.
    func base64(_ key: String, limit: Int) throws(AviaryError) -> [UInt8] {
        let text = try string(key)
        guard text.utf8.count <= (limit + 2) / 3 * 4 else {
            throw GuestWireError.message(context, "\"\(key)\" is more than \(limit) bytes")
        }
        return try base64(key)
    }

    /// Strict base64: the standard alphabet with padding, no line breaks, and only the one
    /// encoding of each content.
    func base64(_ key: String) throws(AviaryError) -> [UInt8] {
        let text = try string(key)
        guard let data = Data(base64Encoded: text), data.base64EncodedString() == text else {
            throw GuestWireError.message(context, "\"\(key)\" is not canonical base64")
        }
        return [UInt8](data)
    }

    func stringMap(_ key: String, limit: Int) throws(AviaryError) -> [String: String] {
        let value = value(key)
        guard case .object(let members) = value else { throw wrongKind(key, value, "an object") }
        guard members.count <= limit else {
            throw GuestWireError.message(context, "\"\(key)\" has more than \(limit) entries")
        }
        var result: [String: String] = [:]
        for (name, member) in members {
            guard case .string(let text) = member else {
                throw wrongKind(key, member, "an object of strings")
            }
            result[name] = text
        }
        return result
    }
}

/// The checks every message runs before it is encoded and after it is decoded.
struct WireCheck {
    /// What a string may contain.
    enum Characters {
        /// ASCII letters, digits, `_`, `.` and `-`.
        case identifier
        /// An ASCII letter, then ASCII letters and digits.
        case word
        /// Printable ASCII without the space (0x21 to 0x7E).
        case visibleASCII
        /// Any character except the C0 and C1 controls and DEL.
        case singleLine
        /// As `singleLine`, and also the tab, the line feed and the carriage return. Each takes
        /// two bytes in JSON, so the worst case of a message stays as with `"`.
        case multiLine
        /// Any character except U+0000.
        case noNUL
        /// An ASCII letter or `_`, then ASCII letters, digits and `_`.
        case environmentName
        /// Starts with `/`; no U+0000.
        case absolutePath
        /// Starts with `/`, then one or more components; no empty, `.` or `..` component, no
        /// C0, C1 or DEL control and no trailing `/`. The root alone is refused.
        case cleanAbsolutePath
        /// Like `cleanAbsolutePath` without the leading `/`.
        case cleanRelativePath
        /// A Unix user name: a lowercase letter or `_`, then lowercase letters, digits, `_`, `-`.
        case userName
        /// The id of a context entry: lowercase ASCII letters, digits and `-`.
        case contextId
    }

    let context: String

    func integer(_ value: Int, _ field: String, _ range: ClosedRange<Int>) throws(AviaryError) {
        guard range.contains(value) else {
            throw GuestWireError.message(
                context,
                "\"\(field)\" is \(value), outside \(range.lowerBound) to \(range.upperBound)")
        }
    }

    /// A container id: 12 to 64 lowercase hexadecimal digits, so it can hold no `/`.
    func containerId(_ id: String) throws(AviaryError) {
        let scalars = id.unicodeScalars
        guard GuestLimits.containerIdBytes.contains(id.utf8.count),
            scalars.allSatisfy({
                (0x30...0x39).contains($0.value) || (0x61...0x66).contains($0.value)
            })
        else {
            throw GuestWireError.message(
                context, "\"id\" is not 12 to 64 lowercase hexadecimal digits")
        }
    }

    /// One row of `containers`, from the untrusted guest.
    func containerRow(_ row: GuestContainerRow) throws(AviaryError) {
        try containerId(row.id)
        for (text, field) in [
            (row.name, "name"), (row.image, "image"), (row.ports, "ports"),
            (row.project, "project"),
        ] {
            try string(text, field, .singleLine, GuestLimits.containerTextBytes, allowEmpty: true)
        }
        try integer(row.exitCode, "exitCode", GuestLimits.containerExitCode)
        try integer(row.startedAt, "startedAt", 0...GuestLimits.maxSafeInteger)
    }

    func count(_ count: Int, _ field: String, _ limit: Int) throws(AviaryError) {
        guard count <= limit else {
            throw GuestWireError.message(context, "\"\(field)\" has more than \(limit) entries")
        }
    }

    func entry(_ entry: ManifestEntry, _ field: String) throws(AviaryError) {
        try string(entry.name, field, .singleLine, GuestLimits.manifestFieldBytes)
        try string(entry.version, field, .singleLine, GuestLimits.manifestFieldBytes)
    }

    func package(_ package: ManifestPackage, _ field: String) throws(AviaryError) {
        try string(package.name, field, .singleLine, GuestLimits.manifestFieldBytes)
        try string(package.version, field, .singleLine, GuestLimits.manifestFieldBytes)
        // Dpkg architectures are words such as `arm64` and `all`, so the
        // identifier characters are enough.
        try string(package.architecture, field, .identifier, GuestLimits.architectureBytes)
    }

    func setuidFile(_ file: ManifestSetuidFile, _ field: String) throws(AviaryError) {
        try string(file.path, field, .absolutePath, GuestLimits.setuidPathBytes)
        let digits = Array(file.mode.utf8)
        guard digits.count == GuestLimits.setuidModeDigits,
            digits.allSatisfy({ (0x30...0x37).contains($0) })
        else {
            throw GuestWireError.message(
                context,
                "\"\(field)\" has a mode that is not \(GuestLimits.setuidModeDigits) octal digits")
        }
        guard file.setuid || file.setgid else {
            throw GuestWireError.message(
                context, "\"\(field)\" has a mode with neither the setuid nor the setgid bit")
        }
    }

    func literal(_ value: String, _ field: String, _ expected: String) throws(AviaryError) {
        guard value == expected else {
            throw GuestWireError.message(
                context, "\"\(field)\" is \(WireJSON.quoted(value)), not \"\(expected)\"")
        }
    }

    /// The fields of `configureRun`.
    func configureRun(_ run: ConfigureRun) throws(AviaryError) {
        try string(run.runId, "runId", .identifier, GuestLimits.identifierBytes)
        try literal(run.shareTag, "shareTag", ConfigureRun.shareTagValue)
        try string(run.mountPath, "mountPath", .cleanAbsolutePath, GuestLimits.pathBytes)
        try literal(
            run.workspaceSubpath, "workspaceSubpath", ConfigureRun.workspaceSubpathValue)
        let user = run.guestUser
        try string(user.name, "guestUser", .userName, GuestLimits.userNameBytes)
        try integer(user.uid, "guestUser uid", GuestLimits.userId)
        try integer(user.gid, "guestUser gid", GuestLimits.userId)
        try string(user.home, "guestUser home", .cleanAbsolutePath, GuestLimits.pathBytes)
        try string(run.workingFolder, "workingFolder", .cleanAbsolutePath, GuestLimits.pathBytes)
        // A prefix by whole components: `/a/bc` is not below `/a/b`.
        let root = Self.components(run.mountPath)
        let working = Self.components(run.workingFolder)
        // With several Direct mount roots the working folder is checked in `directRoots`.
        guard
            !run.directRoots.isEmpty
                || (working.count >= root.count && Array(working.prefix(root.count)) == root)
        else {
            throw GuestWireError.message(
                context, "\"workingFolder\" is not the mount path or below it")
        }
        try count(run.environment.count, "environment", GuestLimits.environmentEntries)
        for (name, value) in run.environment {
            try string(name, "environment", .environmentName, GuestLimits.environmentNameBytes)
            // Single line: the worst case of the message must fit in one frame.
            try string(
                value, "environment", .singleLine, GuestLimits.environmentValueBytes,
                allowEmpty: true)
        }
        try count(run.argv.count, "argv", GuestLimits.argvEntries)
        guard !run.argv.isEmpty else {
            throw GuestWireError.message(context, "\"argv\" has no entry")
        }
        // The program may not be empty; a later argument may be. An argument goes to exec as
        // it is, with no shell between, so it may hold line breaks and tabs (a prompt often
        // does). Other controls stay refused: they would cost six JSON bytes each.
        for (position, argument) in run.argv.enumerated() {
            try string(
                argument, "argv", .multiLine, GuestLimits.argumentBytes,
                allowEmpty: position > 0)
        }
        try string(
            run.caCertificate, "caCertificate", .noNUL, GuestLimits.caCertificateBytes,
            allowEmpty: true)
        try count(run.vmLocalFolders.count, "vmLocalFolders", GuestLimits.vmLocalFolders)
        for folder in run.vmLocalFolders {
            try string(folder, "vmLocalFolders", .cleanRelativePath, GuestLimits.relativePathBytes)
        }
        guard Set(run.vmLocalFolders).count == run.vmLocalFolders.count else {
            throw GuestWireError.message(context, "\"vmLocalFolders\" names a folder twice")
        }
        try count(run.homeFiles.count, "homeFiles", GuestLimits.homeFiles)
        var total = 0
        for file in run.homeFiles {
            try string(file.path, "homeFiles", .cleanRelativePath, GuestLimits.relativePathBytes)
            let digits = Array(file.mode.utf8)
            guard digits.count == GuestLimits.homeFileModeDigits, digits.first == 0x30,
                digits.allSatisfy({ (0x30...0x37).contains($0) })
            else {
                throw GuestWireError.message(
                    context,
                    "\"homeFiles\" has a mode that is not 4 octal digits starting with 0")
            }
            total += file.data.count
        }
        guard total <= GuestLimits.homeFilesBytes else {
            throw GuestWireError.message(
                context,
                "\"homeFiles\" hold \(total) bytes, more than \(GuestLimits.homeFilesBytes)")
        }
        guard Set(run.homeFiles.map(\.path)).count == run.homeFiles.count else {
            throw GuestWireError.message(context, "\"homeFiles\" names a path twice")
        }
        try persist(run.persist)
        try volumes(run)
        try forwardPorts(run)
        try systemFiles(run.systemFiles)
        guard run.agentForm.count <= GuestLimits.agentFormBytes else {
            throw GuestWireError.message(
                context,
                "\"agentForm\" holds \(run.agentForm.count) bytes, more than "
                    + "\(GuestLimits.agentFormBytes)")
        }
        try contextFiles(run.contextFiles)
        try protectedPaths(run)
        try ssh(run.ssh)
        try directRoots(run)
    }

    /// The `directRoots` of `configureRun`: only with `filesystemMode`
    /// `direct` and no `volumes`; at most `ConfigureRun.maxDirectRoots`; entry N has the
    /// sub-folder `root<N>` and a clean absolute path below `/Users/`; none overlaps another;
    /// the first is the run's `mountPath`; the working folder is in one of them.
    func directRoots(_ run: ConfigureRun) throws(AviaryError) {
        let roots = run.directRoots
        guard !roots.isEmpty else { return }
        guard run.filesystemMode == .direct else {
            throw GuestWireError.message(
                context, "\"directRoots\" is set for a run that is not direct")
        }
        guard run.volumes.isEmpty else {
            throw GuestWireError.message(context, "\"directRoots\" and \"volumes\" are both set")
        }
        try count(roots.count, "directRoots", ConfigureRun.maxDirectRoots)
        for (index, root) in roots.enumerated() {
            guard root.subpath == ConfigureRun.directRootSubpath(index) else {
                throw GuestWireError.message(
                    context,
                    "\"directRoots\" entry \(index + 1) has the sub-folder "
                        + "\(WireJSON.quoted(root.subpath)), not "
                        + "\"\(ConfigureRun.directRootSubpath(index))\"")
            }
            try string(root.mountPath, "directRoots", .cleanAbsolutePath, GuestLimits.pathBytes)
            guard root.mountPath.hasPrefix(ConfigureRun.directRootsBase),
                root.mountPath.utf8.count > ConfigureRun.directRootsBase.utf8.count
            else {
                throw GuestWireError.message(
                    context, "a \"directRoots\" mount path is not below \"/Users/\"")
            }
            let writable = root.writable ?? []
            try count(writable.count, "writable", DirectRootMount.maxWritable)
            let rootParts = Self.components(root.mountPath)
            for folder in writable {
                try string(folder, "writable", .cleanAbsolutePath, GuestLimits.pathBytes)
                let parts = Self.components(folder)
                guard parts.count >= rootParts.count,
                    Array(parts.prefix(rootParts.count)) == rootParts
                else {
                    throw GuestWireError.message(
                        context, "a \"writable\" folder is not in its root")
                }
            }
            for other in roots[..<index]
            where ConfigureRun.overlaps(root.mountPath, other.mountPath) {
                throw GuestWireError.message(context, "two \"directRoots\" mount paths overlap")
            }
        }
        guard roots[0].mountPath == run.mountPath else {
            throw GuestWireError.message(
                context, "\"mountPath\" is not the first of \"directRoots\"")
        }
        let working = Self.components(run.workingFolder)
        guard
            roots.contains(where: {
                let root = Self.components($0.mountPath)
                return working.count >= root.count && Array(working.prefix(root.count)) == root
            })
        else {
            throw GuestWireError.message(
                context, "\"workingFolder\" is not in any of \"directRoots\"")
        }
    }

    /// The `ssh` of `configureRun`: one line, an `ssh-ed25519` key, at
    /// most `ConfigureRunSSH.maxKeyBytes`, no control character.
    func ssh(_ ssh: ConfigureRunSSH?) throws(AviaryError) {
        guard let ssh else { return }
        try string(ssh.authorizedKey, "ssh authorizedKey", .singleLine, ConfigureRunSSH.maxKeyBytes)
        guard ssh.authorizedKey.hasPrefix(ConfigureRunSSH.keyPrefix),
            ssh.authorizedKey.utf8.count > ConfigureRunSSH.keyPrefix.utf8.count
        else {
            throw GuestWireError.message(context, "\"ssh authorizedKey\" is not an ssh-ed25519 key")
        }
    }

    /// The `protectedPaths` of `configureRun`: only with
    /// `filesystemMode` `direct`; at most `ConfigureRun.maxProtectedPaths`; each a clean
    /// relative path of at most `ConfigureRun.protectedPathBytes`, none twice. A direct run has
    /// no VM-local folders.
    func protectedPaths(_ run: ConfigureRun) throws(AviaryError) {
        let paths = run.protectedPaths
        guard paths.isEmpty || run.filesystemMode == .direct else {
            throw GuestWireError.message(
                context, "\"protectedPaths\" is set for a run that is not direct")
        }
        // A Direct mount run binds nothing into the project: a VM-local folder would make an
        // empty folder in the person's own project. It also keeps the
        // worst case within one frame.
        guard run.vmLocalFolders.isEmpty || run.filesystemMode != .direct else {
            throw GuestWireError.message(context, "\"vmLocalFolders\" is set for a direct run")
        }
        try count(paths.count, "protectedPaths", ConfigureRun.maxProtectedPaths)
        var seen: Set<[UInt8]> = []  // by bytes, as the guest does
        for path in paths {
            try string(
                path, "protectedPaths", .cleanRelativePath, ConfigureRun.protectedPathBytes)
            guard seen.insert(Array(path.utf8)).inserted else {
                throw GuestWireError.message(context, "\"protectedPaths\" names a path twice")
            }
        }
    }

    /// The `systemFiles` of `configureRun`: at most `GuestLimits.systemFiles`,
    /// `GuestLimits.systemFilesBytes` in all; each path clean, absolute, below `/etc/`, at
    /// most `GuestLimits.systemFilePathBytes`, none twice; each mode `0644` or `0600`.
    func systemFiles(_ files: [RunSystemFile]) throws(AviaryError) {
        try count(files.count, "systemFiles", GuestLimits.systemFiles)
        var total = 0
        // Compared by bytes, as the guest does: Swift's String equality is canonical, so two
        // names that differ in bytes would count as one.
        var seen: Set<[UInt8]> = []
        for file in files {
            try string(
                file.path, "systemFiles", .cleanAbsolutePath, GuestLimits.systemFilePathBytes)
            let parts = Self.components(file.path)
            guard parts.count >= 2, parts[0] == "etc" else {
                throw GuestWireError.message(context, "a \"systemFiles\" path is not below /etc/")
            }
            guard RunSystemFile.modes.contains(file.mode) else {
                throw GuestWireError.message(
                    context, "a \"systemFiles\" mode is not 0644 or 0600")
            }
            guard seen.insert(Array(file.path.utf8)).inserted else {
                throw GuestWireError.message(context, "\"systemFiles\" names a path twice")
            }
            total += file.data.count
        }
        guard total <= GuestLimits.systemFilesBytes else {
            throw GuestWireError.message(
                context,
                "\"systemFiles\" hold \(total) bytes, more than \(GuestLimits.systemFilesBytes)")
        }
    }

    /// The `contextFiles` of `configureRun`: at most `GuestLimits.contextFiles`;
    /// each id of `contextId` characters, none twice; each path clean and relative.
    func contextFiles(_ files: [RunContextFile]) throws(AviaryError) {
        try count(files.count, "contextFiles", GuestLimits.contextFiles)
        var seen: Set<[UInt8]> = []  // by bytes, as the guest does
        for file in files {
            try string(file.id, "contextFiles id", .contextId, GuestLimits.contextIdBytes)
            try string(
                file.path, "contextFiles path", .cleanRelativePath, GuestLimits.relativePathBytes)
            guard seen.insert(Array(file.id.utf8)).inserted else {
                throw GuestWireError.message(context, "\"contextFiles\" names an id twice")
            }
        }
    }

    /// `contextListed` from the untrusted guest: at most `GuestLimits.contextListFiles`; each
    /// name clean and relative or empty, none twice; each size not negative; no file unless
    /// the status is `ok`.
    func contextListed(_ listed: ContextListed) throws(AviaryError) {
        try integer(listed.request, "request", 0...GuestLimits.maxSafeInteger)
        try count(listed.files.count, "files", GuestLimits.contextListFiles)
        guard listed.status == .ok || listed.files.isEmpty else {
            throw GuestWireError.message(context, "\"files\" is not empty with a failed status")
        }
        // Names twice. They are refused, so a number names one file.
        // Compared by bytes, as the guest does: two names that differ in bytes but are
        // canonically equal are two files, and a String set would refuse the listing.
        var seen: Set<[UInt8]> = []
        for file in listed.files {
            try string(
                file.name, "files name", .cleanRelativePath, GuestLimits.relativePathBytes,
                allowEmpty: true)
            try integer(file.size, "files size", 0...GuestLimits.maxSafeInteger)
            guard seen.insert(Array(file.name.utf8)).inserted else {
                throw GuestWireError.message(context, "\"files\" names a file twice")
            }
        }
    }

    /// `contextData` from the untrusted guest: `data` at most `GuestLimits.contextDataBytes`
    /// and not longer than `size`; `truncated` exactly when it is shorter; nothing but zeros
    /// and no data unless the status is `ok`.
    func contextData(_ answer: ContextData) throws(AviaryError) {
        try integer(answer.request, "request", 0...GuestLimits.maxSafeInteger)
        try integer(answer.size, "size", 0...GuestLimits.maxSafeInteger)
        guard answer.data.count <= GuestLimits.contextDataBytes else {
            throw GuestWireError.message(
                context, "\"data\" is more than \(GuestLimits.contextDataBytes) bytes")
        }
        guard answer.status == .ok else {
            guard answer.data.isEmpty, answer.size == 0, !answer.truncated else {
                throw GuestWireError.message(context, "a failed status carries data")
            }
            return
        }
        guard answer.data.count <= answer.size else {
            throw GuestWireError.message(context, "\"data\" is longer than \"size\"")
        }
        guard answer.truncated == (answer.data.count < answer.size) else {
            throw GuestWireError.message(
                context, "\"truncated\" does not match \"data\" and \"size\"")
        }
    }

    /// The `volumes` of `configureRun`: at most `ConfigureRun.maxVolumes`; entry
    /// n (from 1) has the sub-folder `volumes/<n>`; each mount path is clean and absolute, is
    /// not the workspace's mount path nor above or below it, overlaps no other entry, and
    /// passes the guest's own mount path rule.
    /// The `forwardPorts` of `configureRun`: at most `ConfigureRun.maxForwardPorts`,
    /// each in `ConfigureRun.forwardPortRange`, none twice.
    func forwardPorts(_ run: ConfigureRun) throws(AviaryError) {
        try count(run.forwardPorts.count, "forwardPorts", ConfigureRun.maxForwardPorts)
        var seen: Set<Int> = []
        for port in run.forwardPorts {
            try integer(port, "forwardPorts", ConfigureRun.forwardPortRange)
            guard seen.insert(port).inserted else {
                throw GuestWireError.message(context, "\"forwardPorts\" names port \(port) twice")
            }
        }
    }

    func volumes(_ run: ConfigureRun) throws(AviaryError) {
        try count(run.volumes.count, "volumes", ConfigureRun.maxVolumes)
        for (index, volume) in run.volumes.enumerated() {
            guard volume.subpath == ConfigureRun.volumeSubpath(index) else {
                throw GuestWireError.message(
                    context,
                    "\"volumes\" entry \(index + 1) has the sub-folder "
                        + "\(WireJSON.quoted(volume.subpath)), not "
                        + "\"\(ConfigureRun.volumeSubpath(index))\"")
            }
            try string(volume.mountPath, "volumes", .cleanAbsolutePath, GuestLimits.pathBytes)
            if let why = ConfigureRun.mountPathRefusal(volume.mountPath, home: run.guestUser.home) {
                throw GuestWireError.message(context, "a \"volumes\" mount path \(why)")
            }
            guard !ConfigureRun.overlaps(volume.mountPath, run.mountPath) else {
                throw GuestWireError.message(
                    context, "a \"volumes\" mount path overlaps the workspace's mount path")
            }
            for other in run.volumes[..<index]
            where ConfigureRun.overlaps(volume.mountPath, other.mountPath) {
                throw GuestWireError.message(context, "two \"volumes\" mount paths overlap")
            }
        }
    }

    /// The `persist` entries of `configureRun`, checked by `PersistEntry.check`.
    func persist(_ persist: [String]) throws(AviaryError) {
        do {
            try PersistEntry.check(persist)
        } catch {
            throw GuestWireError.message(context, error.description)
        }
    }

    func string(
        _ value: String,
        _ field: String,
        _ characters: Characters,
        _ maxBytes: Int,
        allowEmpty: Bool = false
    ) throws(AviaryError) {
        let length = value.utf8.count
        if length == 0 {
            guard allowEmpty else {
                throw GuestWireError.message(context, "\"\(field)\" is empty")
            }
            return
        }
        guard length <= maxBytes else {
            throw GuestWireError.message(
                context, "\"\(field)\" is \(length) bytes, more than \(maxBytes)")
        }
        guard Self.allowed(value, characters) else {
            throw GuestWireError.message(
                context, "\"\(field)\" holds a character it may not hold")
        }
    }

    static func allowed(_ value: String, _ characters: Characters) -> Bool {
        let scalars = value.unicodeScalars
        func isLetter(_ s: Unicode.Scalar) -> Bool {
            (0x61...0x7A).contains(s.value) || (0x41...0x5A).contains(s.value)
        }
        func isDigit(_ s: Unicode.Scalar) -> Bool { (0x30...0x39).contains(s.value) }
        switch characters {
        case .identifier:
            return scalars.allSatisfy {
                isLetter($0) || isDigit($0) || $0 == "_" || $0 == "." || $0 == "-"
            }
        case .word:
            guard let first = scalars.first, isLetter(first) else { return false }
            return scalars.allSatisfy { isLetter($0) || isDigit($0) }
        case .visibleASCII:
            return scalars.allSatisfy { (0x21...0x7E).contains($0.value) }
        case .singleLine:
            return scalars.allSatisfy {
                !((0x00...0x1F).contains($0.value) || (0x7F...0x9F).contains($0.value))
            }
        case .multiLine:
            return scalars.allSatisfy {
                $0.value == 0x09 || $0.value == 0x0A || $0.value == 0x0D
                    || !((0x00...0x1F).contains($0.value) || (0x7F...0x9F).contains($0.value))
            }
        case .noNUL:
            return !scalars.contains("\u{0}")
        case .environmentName:
            guard let first = scalars.first, isLetter(first) || first == "_" else { return false }
            return scalars.allSatisfy { isLetter($0) || isDigit($0) || $0 == "_" }
        case .absolutePath:
            return scalars.first == "/" && !scalars.contains("\u{0}")
        case .cleanAbsolutePath:
            return scalars.first == "/" && cleanComponents(value.dropFirst())
        case .cleanRelativePath:
            return scalars.first != "/" && cleanComponents(value[...])
        case .userName:
            func lower(_ s: Unicode.Scalar) -> Bool { (0x61...0x7A).contains(s.value) }
            guard let first = scalars.first, lower(first) || first == "_" else { return false }
            return scalars.allSatisfy { lower($0) || isDigit($0) || $0 == "_" || $0 == "-" }
        case .contextId:
            return scalars.allSatisfy {
                (0x61...0x7A).contains($0.value) || isDigit($0) || $0 == "-"
            }
        }
    }

    /// True when `text` is components joined by `/`, none empty, `.` or `..`, with no control.
    private static func cleanComponents(_ text: Substring) -> Bool {
        let controls = text.unicodeScalars.contains {
            (0x00...0x1F).contains($0.value) || (0x7F...0x9F).contains($0.value)
        }
        guard !controls else { return false }
        // Split by byte, as the guest does: a combining mark after `/` must not hide the `/`.
        return text.utf8.split(separator: 0x2F, omittingEmptySubsequences: false)
            .allSatisfy {
                !$0.isEmpty && !$0.elementsEqual([0x2E]) && !$0.elementsEqual([0x2E, 0x2E])
            }
    }

    /// The components of a clean absolute path.
    static func components(_ path: String) -> [Substring] {
        path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
    }
}
