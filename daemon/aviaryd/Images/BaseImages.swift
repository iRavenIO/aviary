import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryVM
import Darwin
import Dispatch
import Foundation
import GRDB
import Synchronization

// The base image build for a Linux agent.
//
// The build runs in two halves. First `avx-imagebuilder` downloads and checks the
// Ubuntu image (step 1), converts it to RAW and grows it (step 2), and writes the cloud-init
// seed (step 3). Then the shared build driver boots a build VM from the RAW with the seed
// attached read-only. cloud-init installs the packages, Node.js, the agent and `aviary-guest`
// and starts the guest last (steps 5 to 7). The host waits for the guest's `hello` with no time
// limit, runs the agent's verify command as a step, and sends `collectManifest`,
// `cleanImage` and `poweroff` (steps 8 and 9). The driver seals the disk into
// `images/base/<base-id>/` and makes it the current Ready version of its base definition and
// agent. Base retention runs after a build that made a version.
//
// A seed whose install fails prints `aviary-base: failed at line N` on the console and powers
// off. The VM then stops before its `hello`, and the driver fails the build at step `hello`
// with the console lines in the log.
//
// The image builder always runs under `sandbox-exec` with `imagebuilder.sb`, in
// Debug and Release builds alike. There is no way to start it without the sandbox.

// MARK: Image builder

/// Where the lines of `avx-imagebuilder` go while it runs.
public typealias ImageBuilderLog = @Sendable (HelperLogLine) -> Void

/// A verified OS image download: the `fetch.Marker` object that `avx-imagebuilder fetch`
/// prints on standard output.
public struct OSImageDownload: Sendable, Equatable, Decodable {
    /// The dated release folder.
    public var release: String
    /// The image's file name in the release folder.
    public var image: String
    /// The absolute path of the verified image in `downloads/<os-image>/`.
    public var imagePath: String
    /// The SHA-256 of the image, as `SHA256SUMS` gives it.
    public var sha256: String
    public var bytes: Int64
    /// True when the image was verified before and nothing was downloaded.
    public var cached: Bool

    public init(
        release: String, image: String, imagePath: String, sha256: String, bytes: Int64,
        cached: Bool = false
    ) {
        self.release = release
        self.image = image
        self.imagePath = imagePath
        self.sha256 = sha256
        self.bytes = bytes
        self.cached = cached
    }

    private enum CodingKeys: String, CodingKey {
        case release, image, imagePath, sha256, bytes, cached
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        release = try values.decode(String.self, forKey: .release)
        image = try values.decode(String.self, forKey: .image)
        imagePath = try values.decode(String.self, forKey: .imagePath)
        sha256 = try values.decode(String.self, forKey: .sha256)
        bytes = try values.decode(Int64.self, forKey: .bytes)
        cached = try values.decodeIfPresent(Bool.self, forKey: .cached) ?? false
    }
}

/// Convert the qcow2 image to RAW and grow it.
public struct ConvertRequest: Sendable, Equatable {
    /// The verified qcow2 image.
    public var source: URL
    /// The RAW file to write. It must not exist yet.
    public var output: URL
    /// The size the RAW file is grown to; it stays sparse.
    public var sizeBytes: UInt64

    public init(source: URL, output: URL, sizeBytes: UInt64) {
        self.source = source
        self.output = output
        self.sizeBytes = sizeBytes
    }
}

/// Write the cloud-init seed of one base build.
public struct SeedRequest: Sendable, Equatable {
    /// The templates folder, `Contents/Resources/cloud-init/`.
    public var templates: URL
    /// The guest binary, written to the seed as `aviary-guest`.
    public var guestBinary: URL
    /// The unit file; its text goes into user-data as `GuestUnit`.
    public var guestUnit: URL
    /// The new base image's id, for `/etc/aviary/image.json` (`ImageID`).
    public var imageId: BaseImageID
    /// cloud-init's instance id (`InstanceID`): the build id.
    public var instanceId: BuildID
    /// The id of the agent the base installs (`-agent`). The image builder
    /// writes only this agent's install script and checks the version against this agent's pin.
    public var agentId: String
    /// The agent's pinned version. The image builder checks it against its own pin for
    /// `agentId` and refuses a difference.
    public var agentVersion: String
    /// The ISO 9660 file to write. It must not exist yet.
    public var output: URL

    public init(
        templates: URL, guestBinary: URL, guestUnit: URL, imageId: BaseImageID,
        instanceId: BuildID, agentId: String, agentVersion: String, output: URL
    ) {
        self.agentId = agentId
        self.templates = templates
        self.guestBinary = guestBinary
        self.guestUnit = guestUnit
        self.imageId = imageId
        self.instanceId = instanceId
        self.agentVersion = agentVersion
        self.output = output
    }
}

/// The three commands of `avx-imagebuilder` a base build uses. `HelperImageBuilder` runs the
/// real helper; tests use a fake.
public protocol ImageBuilderTool: Sendable {
    /// Throws when the image builder may not or cannot start, before anything runs.
    func checkCanStart() throws(AviaryError)
    /// Into `folder` (`downloads/<os-image>/`).
    func fetch(into folder: URL, log: @escaping ImageBuilderLog) async throws(AviaryError)
        -> OSImageDownload
    func convert(_ request: ConvertRequest, log: @escaping ImageBuilderLog)
        async throws(AviaryError)
    func seed(_ request: SeedRequest, log: @escaping ImageBuilderLog) async throws(AviaryError)
    /// Ends the image builders that an `aviaryd` which stopped left running, and returns their
    /// process ids. macOS has no signal to a child when its parent dies, so an image builder
    /// can outlive the daemon and go on writing.
    func endOrphans() async -> [Int32]
}

extension ImageBuilderTool {
    public func endOrphans() async -> [Int32] { [] }
}

/// Runs `avx-imagebuilder` from the app bundle under the helper supervisor, always in its
/// sandbox: `/usr/bin/sandbox-exec -f <Contents/Resources/sandbox/imagebuilder.sb>`.
/// A missing profile or a `sandbox-exec` that cannot start fails the command; nothing starts the
/// helper without the sandbox, in Debug or Release.
///
/// The helper writes JSON lines to standard error, which go to the log; its result is one JSON
/// object on standard output, which it receives as a pipe at descriptor 1. Exit code 0 is
/// success, 1 a failure, 2 a wrong command line.
///
/// The command lines (the contract with the program that builds `convert` and `seed`):
///
///     avx-imagebuilder fetch -dir <downloads/<os-image>/>
///     avx-imagebuilder convert -in <qcow2> -out <raw> -size <bytes>
///     avx-imagebuilder seed -templates <dir> -guest <binary> -unit <unit file>
///         -image-id <base id> -instance-id <build id> -agent-version <version> -out <iso>
///
/// Each runs as (the parameters of `sandbox/imagebuilder.sb`, every path resolved, since the
/// profile compares real paths):
///
///     /usr/bin/sandbox-exec -D HELPER=<helper> -D HELPER_DIR=<its folder>
///         -D INPUTS_DIR=<Contents/Resources> -D OUTPUT_DIR=<folder> -D WORK_DIR=<folder>
///         -f <imagebuilder.sb> <helper> <command> ...
///
/// with `TMPDIR=<WORK_DIR>/tmp` as the whole environment. `OUTPUT_DIR` is
/// `downloads/<os-image>/` for `fetch` and `convert`, and the work folder for `seed`, which reads
/// no download. `WORK_DIR` is the folder of the output file for `convert` and `seed` (the
/// build's staging folder), and the download folder for `fetch`, which writes nothing else.
/// Both folders and `tmp` are made before the start: the profile does not let the tool see
/// their parents.
///
/// Every path is absolute. `fetch` prints a `fetch.Marker`; `convert` and `seed` print
/// `{"path": "<output>", ...}` and leave the output file in place only on success.
public struct HelperImageBuilder: ImageBuilderTool {
    /// The helper's name in logs and in its JSON lines.
    public static let helperName = "avx-imagebuilder"
    /// The most a result on standard output may hold. 1 MiB, far above a marker.
    public static let maxResultBytes = 1 << 20
    /// The profile's file name in `Contents/Resources/sandbox/`.
    public static let profileName = "imagebuilder.sb"
    /// The folder inside the work folder that `TMPDIR` names. The ISO library stages its files
    /// under `TMPDIR`, which the profile allows only inside the work folder.
    // Spec is silent on its name.
    public static let temporaryFolderName = "tmp"
    /// The program that applies the profile and then executes the helper in the same process.
    public static let sandboxExec = HelperSupervisor.sandboxExec

    /// `Contents/Helpers/avx-imagebuilder`.
    public let executable: URL
    /// `Contents/Resources/sandbox/imagebuilder.sb`.
    public let sandboxProfile: URL
    /// The folder the helper may read its inputs from: `Contents/Resources`. The seed's
    /// templates, guest binary and unit file must lie inside it.
    public let inputs: URL
    /// The folder where each running helper has a record, so the next start can end a helper
    /// a dead daemon left (`endOrphans`). Nil keeps no records.
    public let processRecords: URL?

    /// - Parameters:
    ///   - executable: the helper binary.
    ///   - sandboxProfile: `imagebuilder.sb`.
    ///   - inputs: the folder that holds the seed's inputs, `Contents/Resources`.
    ///   - processRecords: `BaseImageBuilder.helperRecordsFolder(in:)` in the daemon.
    public init(
        executable: URL, sandboxProfile: URL, inputs: URL, processRecords: URL? = nil
    ) {
        self.executable = executable
        self.sandboxProfile = sandboxProfile
        self.inputs = inputs
        self.processRecords = processRecords
    }

    /// The image builder of `resources`: its helper, its profile in `sandboxProfiles`, and the
    /// folder that holds `cloud-init/` as the inputs.
    public init(resources: BaseImageResources, processRecords: URL? = nil) {
        self.init(
            executable: resources.imageBuilder,
            sandboxProfile: resources.sandboxProfiles.appendingPathComponent(Self.profileName),
            inputs: resources.cloudInitTemplates.deletingLastPathComponent(),
            processRecords: processRecords)
    }

    /// The image builder of an app bundle, from the helper's place in it
    /// (`Contents/Helpers/avx-imagebuilder`): the profile is
    /// `Contents/Resources/sandbox/imagebuilder.sb` and the inputs `Contents/Resources`.
    public init(executable: URL, processRecords: URL? = nil) {
        let resources = executable.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources", isDirectory: true)
        self.init(
            executable: executable,
            sandboxProfile: resources.appendingPathComponent("sandbox/\(Self.profileName)"),
            inputs: resources, processRecords: processRecords)
    }

    public func endOrphans() async -> [Int32] {
        guard let processRecords else { return [] }
        return await HelperOrphans.end(in: processRecords)
    }

    public func checkCanStart() throws(AviaryError) {
        _ = try startPaths()
    }

    /// The real paths of the helper, its folder, the profile and the inputs, or why the helper
    /// cannot start.
    func startPaths() throws(AviaryError) -> (
        helper: String, helperFolder: String, profile: String, inputs: String
    ) {
        guard executable.path.hasPrefix("/"), let helper = Self.real(executable.path),
            access(helper, X_OK) == 0
        else {
            throw AviaryError(
                .notFound,
                message: "The image builder is missing from the app at \(executable.path).")
        }
        guard sandboxProfile.path.hasPrefix("/"), let profile = Self.real(sandboxProfile.path),
            FileManager.default.isReadableFile(atPath: profile)
        else {
            throw AviaryError(
                .notFound,
                message: "The image builder's sandbox profile is missing at "
                    + "\(sandboxProfile.path), so the image builder cannot start. Aviary never "
                    + "starts it without its sandbox.")
        }
        guard access(Self.sandboxExec, X_OK) == 0 else {
            throw AviaryError(
                .notFound,
                message: "\(Self.sandboxExec) is missing from this Mac, so the image builder "
                    + "cannot start in its sandbox. Aviary never starts it without one.")
        }
        var isFolder: ObjCBool = false
        guard inputs.path.hasPrefix("/"), let inputs = Self.real(inputs.path),
            FileManager.default.fileExists(atPath: inputs, isDirectory: &isFolder),
            isFolder.boolValue
        else {
            throw AviaryError(
                .notFound,
                message: "The app's resources folder \(self.inputs.path) is missing, so the "
                    + "image builder has no inputs.")
        }
        return (
            helper, URL(fileURLWithPath: helper).deletingLastPathComponent().path, profile, inputs
        )
    }

    /// What the supervisor starts for `arguments`: the helper under `sandbox-exec` with the
    /// profile and its parameters, and `TMPDIR` inside `work` as the whole environment. Makes
    /// `work`, its `tmp` folder and `output` first.
    func spec(
        _ arguments: [String], work: URL, output: URL, descriptors: [HandedDescriptor] = []
    ) throws(AviaryError) -> HelperSpec {
        let paths = try startPaths()
        let temporary = work.appendingPathComponent(Self.temporaryFolderName, isDirectory: true)
        for folder in [work, temporary, output] {
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            } catch {
                throw AviaryError(
                    .imageBuildFailed,
                    message: "The image builder's folder \(folder.path) could not be made: "
                        + "\(error.localizedDescription)")
            }
        }
        guard let realWork = Self.real(work.path), let realOutput = Self.real(output.path),
            let realTemporary = Self.real(temporary.path)
        else {
            throw AviaryError(
                .imageBuildFailed,
                message: "The image builder's folders \(work.path) and \(output.path) could not "
                    + "be resolved.")
        }
        return HelperSpec(
            name: Self.helperName, executable: paths.helper, arguments: arguments,
            environment: ["TMPDIR": realTemporary], descriptors: descriptors,
            sandboxProfile: paths.profile,
            sandboxParameters: [
                "HELPER": paths.helper, "HELPER_DIR": paths.helperFolder,
                "INPUTS_DIR": paths.inputs, "OUTPUT_DIR": realOutput, "WORK_DIR": realWork,
            ])
    }

    /// Throws when a seed input is not inside the inputs folder, which is all the profile lets
    /// the helper read.
    func checkInputs(_ request: SeedRequest) throws(AviaryError) {
        let inputs = try startPaths().inputs
        for file in [request.templates, request.guestBinary, request.guestUnit] {
            guard let real = Self.real(file.path), real.hasPrefix(inputs + "/") else {
                throw AviaryError(
                    .imageBuildFailed,
                    message: "The seed input \(file.path) is not inside \(self.inputs.path), the "
                        + "only folder the image builder's sandbox lets it read.")
            }
        }
    }

    static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: Command lines

    public static func fetchArguments(folder: URL) -> [String] {
        ["fetch", "-dir", folder.path]
    }

    public static func convertArguments(_ request: ConvertRequest) -> [String] {
        [
            "convert", "-in", request.source.path, "-out", request.output.path,
            "-size", String(request.sizeBytes),
        ]
    }

    public static func seedArguments(_ request: SeedRequest) -> [String] {
        [
            "seed", "-templates", request.templates.path, "-guest", request.guestBinary.path,
            "-unit", request.guestUnit.path, "-image-id", request.imageId.rawValue,
            "-instance-id", request.instanceId.rawValue, "-agent", request.agentId,
            "-agent-version", request.agentVersion, "-out", request.output.path,
        ]
    }

    // MARK: Commands

    public func fetch(into folder: URL, log: @escaping ImageBuilderLog) async throws(AviaryError)
        -> OSImageDownload
    {
        // `fetch` writes only into the download folder, so that folder is its work folder too.
        let output = try await run(
            Self.fetchArguments(folder: folder), work: folder, output: folder, log: log)
        let download: OSImageDownload
        do {
            download = try JSONDecoder().decode(OSImageDownload.self, from: output)
        } catch {
            throw Self.badResult("fetch", "it is not a download marker")
        }
        guard ContentHash.isSHA256Hex(download.sha256) else {
            throw Self.badResult("fetch", "the image's SHA-256 is not valid")
        }
        let image = URL(fileURLWithPath: download.imagePath)
        guard download.imagePath.hasPrefix("/"),
            image.deletingLastPathComponent().standardizedFileURL.path
                == folder.standardizedFileURL.path,
            FileManager.default.fileExists(atPath: image.path)
        else {
            throw Self.badResult("fetch", "the image is not in \(folder.path)")
        }
        return download
    }

    public func convert(_ request: ConvertRequest, log: @escaping ImageBuilderLog)
        async throws(AviaryError)
    {
        let output = try await run(
            Self.convertArguments(request), work: request.output.deletingLastPathComponent(),
            output: request.source.deletingLastPathComponent(), log: log)
        try Self.checkPathResult(output, command: "convert", expected: request.output)
    }

    public func seed(_ request: SeedRequest, log: @escaping ImageBuilderLog)
        async throws(AviaryError)
    {
        try checkInputs(request)
        let work = request.output.deletingLastPathComponent()
        let output = try await run(Self.seedArguments(request), work: work, output: work, log: log)
        try Self.checkPathResult(output, command: "seed", expected: request.output)
    }

    /// Starts the helper in its sandbox with `work` and `output` as its folders, collects its
    /// result from descriptor 1 and waits for its exit. A cancel stops the helper (SIGTERM,
    /// then SIGKILL).
    func run(
        _ arguments: [String], work: URL, output: URL, log: @escaping ImageBuilderLog
    ) async throws(AviaryError) -> Data {
        let command = arguments.first ?? ""
        let unstarted = try spec(arguments, work: work, output: output)
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else {
            throw AviaryError(
                .internal,
                message: "Aviary could not create the result pipe of the image builder: "
                    + "\(String(cString: strerror(errno))).")
        }
        let (readEnd, writeEnd) = (ends[0], ends[1])
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)

        let lines = HelperLines()
        let supervisor = HelperSupervisor { line in
            lines.add(line)
            log(line)
        }
        var spec = unstarted
        spec.descriptors = [.owned(writeEnd, as: 1)]
        let process: HelperProcess
        do {
            process = try await supervisor.start(spec)
        } catch {
            // The supervisor leaves the descriptors to the caller when the start fails.
            close(readEnd)
            close(writeEnd)
            throw error
        }
        // `sandbox-exec` applies the profile and executes the helper in its own process, so the
        // pid is the helper's. The record names the helper, which the process becomes.
        let record = processRecords.flatMap {
            HelperOrphans.record(process.pid, executable: spec.executable, in: $0)
        }
        let reader = Task { await Self.readAll(readEnd, limit: Self.maxResultBytes) }
        let exit = await withTaskCancellationHandler {
            await process.waitForExit()
        } onCancel: {
            Task { await supervisor.stop(process) }
        }
        if let record { unlink(record.path) }
        let (output, overflow) = await reader.value
        await lines.settle()
        if Task.isCancelled {
            throw AviaryError(
                .imageBuildFailed, message: "The image builder's \(command) was cancelled.")
        }
        switch exit {
        case .exited(code: 0):
            break
        case .exited(code: 2):
            throw AviaryError(
                .internal,
                message: "The image builder refused its command line for \(command): "
                    + lines.failureText())
        case .exited(let code):
            if let refusal = lines.sandboxRefusal() {
                throw AviaryError(
                    .imageBuildFailed,
                    message: "The image builder could not start in its sandbox for \(command) "
                        + "(exit code \(code)): \(refusal)")
            }
            throw AviaryError(
                .imageBuildFailed,
                message: "The image builder's \(command) failed (exit code \(code)): "
                    + lines.failureText())
        case .signaled(let signal):
            throw AviaryError(
                .imageBuildFailed,
                message: "The image builder's \(command) was ended by signal \(signal).")
        case .unknown:
            throw AviaryError(
                .imageBuildFailed,
                message: "The image builder's \(command) ended and its exit status was lost.")
        }
        guard !overflow else {
            throw Self.badResult(command, "it is larger than \(Self.maxResultBytes) bytes")
        }
        return output
    }

    /// Reads `fd` to its end on a background queue and closes it.
    private static func readAll(_ fd: Int32, limit: Int) async -> (Data, Bool) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var data = Data()
                var overflow = false
                var chunk = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                    if count > 0 {
                        if data.count + count <= limit {
                            data.append(contentsOf: chunk[0..<count])
                        } else {
                            overflow = true
                        }
                        continue
                    }
                    if count < 0 && errno == EINTR { continue }
                    break
                }
                close(fd)
                continuation.resume(returning: (data, overflow))
            }
        }
    }

    private static func checkPathResult(_ output: Data, command: String, expected: URL)
        throws(AviaryError)
    {
        guard let object = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any],
            let path = object["path"] as? String
        else {
            throw badResult(command, "it has no \"path\"")
        }
        guard
            URL(fileURLWithPath: path).standardizedFileURL.path
                == expected.standardizedFileURL.path,
            FileManager.default.fileExists(atPath: expected.path)
        else {
            throw badResult(command, "it does not name \(expected.path)")
        }
    }

    private static func badResult(_ command: String, _ problem: String) -> AviaryError {
        AviaryError(
            .imageBuildFailed,
            message: "The image builder's \(command) gave a result Aviary cannot use: \(problem).")
    }
}

/// The standard error lines of one helper run.
final class HelperLines: Sendable {
    private let lines = Mutex<[HelperLogLine]>([])

    func add(_ line: HelperLogLine) { lines.withLock { $0.append(line) } }

    var all: [HelperLogLine] { lines.withLock { $0 } }

    /// Waits until the last lines have arrived: the log pipe is read on its own queue, so its
    /// last lines can come just after the exit. Returns once no line came for 50 ms, or after
    /// one second.
    func settle() async {
        var last = -1
        var quiet = 0
        for _ in 0..<100 {
            let count = lines.withLock { $0.count }
            if count == last {
                quiet += 1
                if quiet >= 5 { return }
            } else {
                last = count
                quiet = 0
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The line of `sandbox-exec` itself when it refused to start the helper: a bad or missing
    /// profile. Its deprecation notice does not count.
    func sandboxRefusal() -> String? {
        all.last {
            $0.text.hasPrefix("sandbox-exec:") && !$0.text.contains("deprecated")
        }?.text
    }

    /// The last error the helper reported: the `msg` and `error` of its last JSON line at
    /// level ERROR, or else its last line.
    func failureText() -> String {
        let all = self.all
        for line in all.reversed() where line.isJSONObject {
            guard
                let object = (try? JSONSerialization.jsonObject(with: Data(line.text.utf8)))
                    as? [String: Any],
                (object["level"] as? String) == "ERROR"
            else { continue }
            let event = object["msg"] as? String ?? "error"
            if let error = object["error"] as? String { return "\(event): \(error)" }
            return event
        }
        return all.last?.text ?? "it reported nothing"
    }
}

// MARK: Orphans

/// The records of running image builders, and the end of those a dead daemon left.
///
/// macOS sends a child no signal when its parent dies, so an image builder can outlive
/// `aviaryd` and keep writing a RAW file or a download. Each helper run
/// writes `<pid>.json` into the records folder with its own start time and executable, and the
/// daemon's pid and start time; it removes the file once the helper has been reaped. At the next
/// start the sweep ends every recorded helper whose daemon is gone and that is still the same
/// process (same pid, start time and executable, so a reused pid is never signalled).
// Spec is silent on helpers that outlive the daemon. The wait after SIGTERM is the helper
// supervisor's grace of 5 seconds, then SIGKILL.
enum HelperOrphans {
    struct Start: Codable, Equatable {
        var seconds: UInt64
        var micros: UInt64
    }

    struct Record: Codable, Equatable {
        var pid: Int32
        var start: Start
        var executable: String
        var owner: Int32
        var ownerStart: Start
    }

    static let grace: Duration = HelperSupervisor.defaultGracePeriod

    /// The start time of process `pid`, or nil when it is gone or a zombie.
    static func start(of pid: Int32) -> Start? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
            info.pbi_status != UInt32(SZOMB)
        else { return nil }
        return Start(seconds: info.pbi_start_tvsec, micros: info.pbi_start_tvusec)
    }

    /// The executable of process `pid`, or nil when it cannot be read.
    static func executable(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard count > 0 else { return nil }
        return String(
            decoding: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Writes the record of helper `pid`, run by this process, whose program is `executable`
    /// (a real path). Returns its file, or nil when it could not be written (the helper then
    /// runs without one).
    ///
    /// The helper starts as `sandbox-exec`, which applies the profile and then executes the
    /// helper in the same process: same pid, same start time. The record names the helper's
    /// program, not what the process runs at this moment.
    static func record(_ pid: Int32, executable path: String, in folder: URL) -> URL? {
        let me = getpid()
        guard let helperStart = Self.start(of: pid), let ownerStart = Self.start(of: me) else {
            return nil
        }
        let record = Record(
            pid: pid, start: helperStart, executable: path, owner: me, ownerStart: ownerStart)
        let file = folder.appendingPathComponent("\(pid).json", isDirectory: false)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(record).write(to: file, options: .atomic)
        } catch {
            return nil
        }
        return file
    }

    /// True when the recorded helper still runs as the same process: same pid and start time,
    /// running the helper, or still `sandbox-exec` when the daemon died before the exec.
    static func isRunning(_ record: Record) -> Bool {
        guard start(of: record.pid) == record.start, let path = executable(of: record.pid) else {
            return false
        }
        return path == record.executable || path == HelperSupervisor.sandboxExec
    }

    /// Ends every recorded helper whose daemon is gone and removes its record. A record of this
    /// process, or of a daemon that still runs, stays. Returns the ended helpers' pids.
    static func end(in folder: URL) async -> [Int32] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var ended: [Int32] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            let file = folder.appendingPathComponent(name, isDirectory: false)
            guard let data = try? Data(contentsOf: file),
                let record = try? JSONDecoder().decode(Record.self, from: data)
            else {
                // A record that cannot be read names no process to end.
                unlink(file.path)
                continue
            }
            if record.owner == getpid() { continue }
            if start(of: record.owner) == record.ownerStart { continue }
            if isRunning(record) {
                await terminate(record)
                ended.append(record.pid)
            }
            unlink(file.path)
        }
        return ended
    }

    /// SIGTERM, then SIGKILL after the grace, each only while the process is still the same.
    private static func terminate(_ record: Record) async {
        for signal in [SIGTERM, SIGKILL] {
            guard isRunning(record) else { return }
            kill(record.pid, signal)
            let clock = ContinuousClock()
            let deadline = clock.now + grace
            while clock.now < deadline, isRunning(record) {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}

// MARK: Bundle

/// The files of the app bundle a base build reads.
public struct BaseImageResources: Sendable, Equatable {
    /// `Contents/Helpers/avx-imagebuilder`.
    public var imageBuilder: URL
    /// `Contents/Resources/guest/aviary-guest-linux-arm64`.
    public var guestBinary: URL
    /// `Contents/Resources/guest/aviary-guest.service`.
    public var guestUnit: URL
    /// `Contents/Resources/cloud-init/`, the seed templates.
    public var cloudInitTemplates: URL
    /// `Contents/Resources/agents/`, the agent definitions.
    public var agents: URL
    /// `Contents/Resources/sandbox/`, the helpers' sandbox profiles.
    public var sandboxProfiles: URL
    /// `Contents/Resources/rules/`, the model API rules `av-proxy` reads.
    public var gatewayRules: URL
    /// `Contents/Resources/hook-sets/`, one folder per agent, one `<set>.json` per hook set. Never read as an agent definition.
    public var hookSets: URL
    /// `Contents/Resources/built-in-rules/rules.json`, the rules an agent definition names.
    public var builtInRules: URL

    /// `Contents/Helpers`, the folder with the image builder and the gateway helpers.
    public var helpers: URL { imageBuilder.deletingLastPathComponent() }

    public init(
        imageBuilder: URL, guestBinary: URL, guestUnit: URL, cloudInitTemplates: URL, agents: URL,
        sandboxProfiles: URL? = nil, gatewayRules: URL? = nil, hookSets: URL? = nil,
        builtInRules: URL? = nil
    ) {
        let resources = guestBinary.deletingLastPathComponent().deletingLastPathComponent()
        self.builtInRules =
            builtInRules
            ?? resources.appendingPathComponent("built-in-rules/rules.json", isDirectory: false)
        self.sandboxProfiles =
            sandboxProfiles ?? resources.appendingPathComponent("sandbox", isDirectory: true)
        self.gatewayRules =
            gatewayRules ?? resources.appendingPathComponent("rules", isDirectory: true)
        self.hookSets = hookSets ?? resources.appendingPathComponent("hook-sets", isDirectory: true)
        self.imageBuilder = imageBuilder
        self.guestBinary = guestBinary
        self.guestUnit = guestUnit
        self.cloudInitTemplates = cloudInitTemplates
        self.agents = agents
    }

    /// The files inside an app bundle's `Contents` folder.
    public init(bundleContents contents: URL) {
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        let guest = resources.appendingPathComponent("guest", isDirectory: true)
        self.init(
            imageBuilder: contents.appendingPathComponent("Helpers/avx-imagebuilder"),
            guestBinary: guest.appendingPathComponent("aviary-guest-linux-arm64"),
            guestUnit: guest.appendingPathComponent("aviary-guest.service"),
            cloudInitTemplates: resources.appendingPathComponent("cloud-init", isDirectory: true),
            agents: resources.appendingPathComponent("agents", isDirectory: true))
    }

    /// The definition of agent `id`, `agents/<id>.json`.
    public func agentDefinition(_ id: String) throws -> AgentDefinition {
        guard id.wholeMatch(of: #/[a-z0-9][a-z0-9-]*/#) != nil else {
            throw AviaryError(.notFound, message: "There is no agent \"\(id)\".")
        }
        return try AgentDefinition.load(contentsOf: agents.appendingPathComponent("\(id).json"))
    }

    /// Every definition of the folder that loads, by file name. One that does not load is left
    /// out, so it names no source and no file.
    public func allAgentDefinitions() -> [AgentDefinition] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: agents.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted().compactMap {
            try? AgentDefinition.load(contentsOf: agents.appendingPathComponent($0))
        }
    }

    /// The most bytes of a hook set file.
    public static let maxHookSetBytes = 16 * 1024

    /// The settings part of hook set `set` of agent `agent`, `hook-sets/<agent>/<set>.json`:
    /// one JSON object of at most 16 KiB. Both names must pass
    /// `AgentModelValue.isValid` (no `/`) and must not start with `.` (so not `.` or `..`),
    /// so neither can leave the folder.
    public func hookSetSettings(agent: String, set: String) throws -> Data {
        guard AgentModelValue.isValid(agent), AgentModelValue.isValid(set),
            !agent.hasPrefix("."), !set.hasPrefix(".")
        else {
            throw AviaryError(.notFound, message: "There is no such hook set.")
        }
        let url = hookSets.appendingPathComponent(agent, isDirectory: true)
            .appendingPathComponent("\(set).json")
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: Self.maxHookSetBytes + 1) ?? Data()
        } catch {
            throw AviaryError(
                .notFound, message: "The hook set \(set) of agent \(agent) cannot be read.")
        }
        guard data.count <= Self.maxHookSetBytes else {
            throw AviaryError(
                .internal, message: "The hook set \(set) of agent \(agent) is over 16 KiB.")
        }
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw AviaryError(
                .internal, message: "The hook set \(set) of agent \(agent) is not a JSON object.")
        }
        return data
    }

    /// Throws `notFound` for a file or folder the build needs that is not there.
    func check() throws(AviaryError) {
        for (url, folder) in [
            (guestBinary, false), (guestUnit, false), (cloudInitTemplates, true),
        ] {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder),
                isFolder.boolValue == folder
            else {
                throw AviaryError(
                    .notFound,
                    message: "The app is missing \(url.lastPathComponent), which a base image "
                        + "build needs (\(url.path)).")
            }
        }
    }
}

// MARK: Requests and outcomes

/// One base image build.
public struct BaseBuildRequest: Sendable {
    /// The agent whose base image this is; its version must be pinned.
    public var agent: AgentDefinition
    /// The base definition: `ubuntu-24.04`, the only one in v1.
    public var baseDefinition: String
    public var trigger: BuildTrigger
    /// The size the disk is grown to: the default of `image.disk`.
    public var diskBytes: UInt64
    /// `advanced.keepVM`.
    public var keepVM: Bool
    public var profile: BuildVMProfile
    /// How the build VM's start treats the memory budget. A person's build is refused when it
    /// does not fit beside the running VMs; one a run start began may wait.
    public var memory: BuildMemoryRule

    /// `memory` nil takes the rule of `trigger` (`BuildMemoryRule.forBaseBuild`).
    public init(
        agent: AgentDefinition, baseDefinition: String = EffectiveImage.linuxBase,
        trigger: BuildTrigger = .manual, diskBytes: UInt64 = BaseImageBuilder.defaultDiskBytes,
        keepVM: Bool = false, profile: BuildVMProfile = .small, memory: BuildMemoryRule? = nil
    ) {
        self.memory = memory ?? BuildMemoryRule.forBaseBuild(trigger)
        self.agent = agent
        self.baseDefinition = baseDefinition
        self.trigger = trigger
        self.diskBytes = diskBytes
        self.keepVM = keepVM
        self.profile = profile
    }
}

/// How a base image build ended, with the targets (L3274).
public struct BaseBuildOutcome: Sendable, Equatable {
    public var report: BuildReport
    /// True when the OS image was verified before and nothing was downloaded.
    public var downloadCached: Bool
    /// The whole build, from the download to the activation, in milliseconds.
    public var durationMs: Int64
    /// The real disk use of the sealed disk, for a build that made a version.
    public var diskBytes: Int64?
    /// At most 10 minutes (on a 100 Mbit/s connection).
    public var meetsDurationTarget: Bool
    /// At most 8 GB of real disk use.
    public var meetsDiskTarget: Bool
    /// The base versions base retention deleted after the build.
    public var deletedVersions: [String]

    public init(
        report: BuildReport, downloadCached: Bool, durationMs: Int64, diskBytes: Int64?,
        meetsDurationTarget: Bool, meetsDiskTarget: Bool, deletedVersions: [String]
    ) {
        self.report = report
        self.downloadCached = downloadCached
        self.durationMs = durationMs
        self.diskBytes = diskBytes
        self.meetsDurationTarget = meetsDurationTarget
        self.meetsDiskTarget = meetsDiskTarget
        self.deletedVersions = deletedVersions
    }
}

// MARK: Builder

/// The steps for one Linux base image, through the shared build driver.
public struct BaseImageBuilder: Sendable {
    /// The folder under `downloads/` that holds the verified Ubuntu image.
    // Spec is silent on the name of `downloads/<os-image>/`: the OS and the architecture.
    public static let osImageName = "ubuntu-24.04-arm64"
    /// The default disk size, the default of `image.disk`.
    public static let defaultDiskBytes = UInt64(100) << 30
    /// The duration target: 10 minutes.
    public static let durationTargetMs: Int64 = 10 * 60 * 1000
    /// The disk target: 8 GB of real disk use.
    public static let diskTargetBytes = Int64(FreeSpace.baseImageTargetBytes)
    /// Names of the preparation steps, shown in the log and stored as `failedStep`.
    // Spec is silent on these names.
    public static let fetchStep = "fetch"
    public static let convertStep = "convert"
    public static let seedStep = "seed"
    /// File names in a build's staging folder.
    public static let stagingDiskName = "disk.raw"
    public static let seedFileName = "seed.iso"

    public let driver: BuildDriver
    public let tool: any ImageBuilderTool
    public let resources: BaseImageResources
    /// The guest binary of the bundle, as `GuestBinary.read` gives it.
    public let guest: GuestBinary
    let ids: ULIDGenerator
    let helperLog: ImageBuilderLog

    /// - Parameters:
    ///   - driver: the shared build driver.
    ///   - tool: the image builder; `HelperImageBuilder` in the daemon.
    ///   - resources: the files of the app bundle.
    ///   - guest: the guest binary of `resources`; its digest goes into the key.
    ///   - helperLog: every line the image builder writes, as it comes.
    public init(
        driver: BuildDriver, tool: any ImageBuilderTool, resources: BaseImageResources,
        guest: GuestBinary, ids: ULIDGenerator = ULIDGenerator(),
        helperLog: @escaping ImageBuilderLog = { _ in }
    ) {
        self.driver = driver
        self.tool = tool
        self.resources = resources
        self.guest = guest
        self.ids = ids
        self.helperLog = helperLog
    }

    /// `downloads/<os-image>/`, shared by every agent's base.
    public var downloadFolder: URL {
        driver.folder.downloads.appendingPathComponent(Self.osImageName, isDirectory: true)
    }

    /// `images/.staging/`: the converted disk and the seed of each base build in preparation.
    // Spec is silent on where the RAW disk and the seed wait for the build VM. They stay out of
    // the build folder, which holds only what the build seals, and are deleted when the build
    // ends.
    public var stagingRoot: URL {
        driver.folder.images.appendingPathComponent(".staging", isDirectory: true)
    }

    public func stagingFolder(_ id: BuildID) -> URL {
        stagingRoot.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    /// `images/.staging/.helpers/`: the records of running image builders
    /// (`HelperImageBuilder.processRecords`). Its name is not a build id, so the staging sweep
    /// leaves the folder itself alone.
    public static func helperRecordsFolder(in folder: DataFolder) -> URL {
        folder.images.appendingPathComponent(".staging/.helpers", isDirectory: true)
    }

    // MARK: Build

    /// Builds the base image of `request.agent` and makes it current.
    ///
    /// Throws, recording nothing, when the build cannot start: an unpinned agent version, a
    /// base definition v1 does not build, a Release build, a file missing from the app,
    /// or less than 13 GB free. A failure after that is recorded as a failed build
    /// and returned, as the driver does; it leaves no base version and no folder.
    public func build(_ request: BaseBuildRequest) async throws(AviaryError) -> BaseBuildOutcome {
        let startedAt = driver.wallClock()
        let agent = request.agent
        try Self.checkStart(request)
        try tool.checkCanStart()
        try resources.check()
        let fileDigest = try GuestBinary.sha256OfFile(at: resources.guestBinary)
        guard fileDigest == guest.sha256 else {
            throw AviaryError(
                .internal,
                message: "The guest binary in the app changed after aviaryd started. Start "
                    + "aviaryd again, then build again.")
        }
        try driver.checkFreeSpace()
        // A person's build that does not fit beside the running VMs is refused
        // now, before the download, with no row. It is checked again when its VM starts.
        if request.memory == .refuse {
            let check = await driver.host.memoryCheck(request.profile.memoryBytes)
            guard check.fits else {
                throw AviaryError(.capacity, message: BuildMemoryRule.refusal(check))
            }
        }
        await sweepStaging()

        let buildId = BuildID(generator: ids)
        let baseId = BaseImageID(generator: ids)
        let line = ImageLine.base(
            baseDefinition: request.baseDefinition, agentId: agent.id, guest: .linux)
        let staging = stagingFolder(buildId)
        // The row comes first, before the staging folder exists, so the build has a row for its
        // whole life (state Building) and its folder is never left without an owner
        // that a sweep could take for abandoned.
        try await driver.recordQueued(buildId, line: line, trigger: request.trigger)
        let prepared: Prepared
        do {
            prepared = try await prepare(
                request, buildId: buildId, baseId: baseId, staging: staging)
        } catch {
            try? DiskOps.deleteFolder(at: staging)
            let report = await recordPreparationEnd(
                error, buildId: buildId, line: line, trigger: request.trigger,
                startedAt: startedAt)
            return outcome(report, cached: false, startedAt: startedAt, deleted: [])
        }

        // The request was checked for a pinned version, so this does not throw here. If it
        // ever did, the agent would be missing and the verify step would fail the build.
        let steps =
            (try? BuildJob.baseBuildSteps(agent)) ?? [BuildJob.agentVerifyStep(agent, index: 1)]
        var job = BuildJob(
            buildId: buildId, line: line, trigger: request.trigger, imageKey: prepared.key,
            imageId: .base(baseId), role: .baseBuild,
            // Spec is silent on the `vms.imageId` of a base build VM, which boots from the OS
            // image rather than from an image version: it is the base being built.
            vmImageId: .base(baseId), sourceDisk: prepared.disk, diskBytes: request.diskBytes,
            seedDisk: prepared.seed, steps: steps,
            cleanPath: "", base: nil, configSchema: nil, configHash: nil,
            guestVersion: guest.version, agentVersion: agent.install.version,
            keepVM: request.keepVM, profile: request.profile,
            // Spec is silent on a base build whose key a Ready version already has. A base is
            // rebuilt on request or weekly to take in new packages from the Ubuntu archive,
            // which the key cannot see, so it always builds.
            skipIfKeyExists: false,
            // The build reaches its own agent's download hosts, never another's.
            network: .base(agentId: agent.id), memory: request.memory)
        job.recipeDigest = prepared.recipe
        let report: BuildReport
        do {
            report = try await driver.submit(job)
        } catch {
            try? DiskOps.deleteFolder(at: staging)
            // The row recorded above must not stay queued.
            let stop = PreparationStop(
                step: "queue", message: error.message, cancelled: false,
                log: BuildLog.appending(error.message, to: Data(), time: driver.wallClock()))
            let ended = await recordPreparationEnd(
                stop, buildId: buildId, line: line, trigger: request.trigger,
                startedAt: startedAt)
            return outcome(
                ended, cached: prepared.download.cached, startedAt: startedAt, deleted: [])
        }
        try? DiskOps.deleteFolder(at: staging)
        let deleted = report.outcome == .built ? await applyRetention(line) : []
        return outcome(
            report, cached: prepared.download.cached, startedAt: startedAt, deleted: deleted)
    }

    /// What steps 1 to 3 made.
    struct Prepared: Sendable {
        var download: OSImageDownload
        var disk: URL
        var seed: URL
        var key: String
        var recipe: String
    }

    /// A preparation step that failed.
    struct PreparationStop: Error {
        var step: String
        var message: String
        var cancelled: Bool
        var log: Data
    }

    /// Steps 1 to 3 and the image key.
    private func prepare(
        _ request: BaseBuildRequest, buildId: BuildID, baseId: BaseImageID, staging: URL
    ) async throws(PreparationStop) -> Prepared {
        let log = PreparationLog(now: driver.wallClock)
        let helperLog = self.helperLog
        let sink: ImageBuilderLog = { line in
            log.add("\(line.helper): \(line.text)")
            helperLog(line)
        }
        var step = Self.fetchStep
        do throws(AviaryError) {
            log.add(
                "Base image \(baseId.rawValue) of \(request.baseDefinition) for "
                    + "\(request.agent.id) \(request.agent.install.version): build "
                    + "\(buildId.rawValue).")
            try checkCancel(step)
            try Self.makeFolder(stagingRoot)
            try Self.makeFolder(staging)

            let download = try await tool.fetch(into: downloadFolder, log: sink)
            log.add(
                "The OS image \(download.image) of release \(download.release) is verified "
                    + "(SHA-256 \(download.sha256))\(download.cached ? ", from the cache" : "").")
            try checkCancel(step)

            step = Self.convertStep
            let disk = staging.appendingPathComponent(Self.stagingDiskName)
            try await tool.convert(
                ConvertRequest(
                    source: URL(fileURLWithPath: download.imagePath), output: disk,
                    sizeBytes: request.diskBytes),
                log: sink)
            log.add("Converted to RAW and grown to \(request.diskBytes) bytes.")
            try checkCancel(step)

            step = Self.seedStep
            let seed = staging.appendingPathComponent(Self.seedFileName)
            try await tool.seed(
                SeedRequest(
                    templates: resources.cloudInitTemplates, guestBinary: resources.guestBinary,
                    guestUnit: resources.guestUnit, imageId: baseId, instanceId: buildId,
                    agentId: request.agent.id, agentVersion: request.agent.install.version,
                    output: seed),
                log: sink)
            log.add("Wrote the cloud-init seed.")
            try checkCancel(step)

            step = "image key"
            let key = try baseImageKey(request, download: download)
            return Prepared(
                download: download, disk: disk, seed: seed, key: key,
                recipe: try recipeDigest(request))
        } catch {
            let cancelled = Task.isCancelled
            log.add(
                cancelled
                    ? "The build was cancelled at step \"\(step)\"."
                    : "The build failed at step \"\(step)\": \(error.message)")
            throw PreparationStop(
                step: step, message: cancelled ? "The build was cancelled." : error.message,
                cancelled: cancelled, log: log.data)
        }
    }

    private func checkCancel(_ step: String) throws(AviaryError) {
        if Task.isCancelled {
            throw AviaryError(.imageBuildFailed, message: "The build was cancelled at \(step).")
        }
    }

    /// Records the end of a build that ended before its build VM: failed or cancelled, with the
    /// preparation's log. Nothing else changes. The write is shielded from a cancel, which is
    /// often why the build ended.
    private func recordPreparationEnd(
        _ stop: PreparationStop, buildId: BuildID, line: ImageLine, trigger: BuildTrigger,
        startedAt: EpochMicroseconds
    ) async -> BuildReport {
        let endedAt = driver.wallClock()
        let hash = try? driver.blobs.put(stop.log)
        let id = buildId.rawValue
        let state: BuildState = stop.cancelled ? .cancelled : .failed
        let step = stop.step
        do {
            try await driver.shieldedWrite("record the end of the build") { db in
                try BuildDriver.endBuild(
                    db, id: id, state: state, endedAt: endedAt, failedStep: step,
                    logBlob: hash, imageId: nil, startedAt: startedAt)
            }
        } catch {
            driver.notes(
                "The end of build \(buildId.rawValue) could not be recorded: \(error.message)")
        }
        return BuildReport(
            buildId: buildId, outcome: stop.cancelled ? .cancelled : .failed,
            failedStep: stop.step, message: stop.message, logBlob: hash)
    }

    private func outcome(
        _ report: BuildReport, cached: Bool, startedAt: EpochMicroseconds, deleted: [String]
    ) -> BaseBuildOutcome {
        let durationMs = max(0, (driver.wallClock() - startedAt) / 1000)
        let disk = report.outcome == .built ? report.image?.sizeBytes : nil
        let result = BaseBuildOutcome(
            report: report, downloadCached: cached, durationMs: durationMs, diskBytes: disk,
            meetsDurationTarget: durationMs <= Self.durationTargetMs,
            meetsDiskTarget: disk.map { $0 <= Self.diskTargetBytes } ?? false,
            deletedVersions: deleted)
        if report.outcome == .built {
            if !result.meetsDurationTarget {
                driver.notes(
                    "Base build \(report.buildId.rawValue) took \(durationMs / 1000) s, over the "
                        + "target of \(Self.durationTargetMs / 1000) s.")
            }
            if !result.meetsDiskTarget {
                driver.notes(
                    "Base build \(report.buildId.rawValue) uses \(disk ?? -1) bytes of disk, over "
                        + "the target of \(Self.diskTargetBytes) bytes.")
            }
        }
        return result
    }

    // MARK: Checks

    /// The refusals before anything starts.
    static func checkStart(_ request: BaseBuildRequest) throws(AviaryError) {
        guard request.baseDefinition == EffectiveImage.linuxBase else {
            throw AviaryError(
                .configInvalid,
                message: "Only the base \(EffectiveImage.linuxBase) is built in this version of "
                    + "Aviary, not \"\(request.baseDefinition)\".")
        }
        do {
            _ = try request.agent.install.resolvedScript()
        } catch {
            let message = (error as? AviaryError)?.message ?? "\(error)"
            throw AviaryError(
                .imageBuildFailed,
                message: "The base image of \(request.agent.name) cannot be built: \(message) "
                    + "Pin the version in the agent definition first.")
        }
        guard request.diskBytes > 0 else {
            throw AviaryError(.internal, message: "A base image disk must be larger than zero.")
        }
    }

    // MARK: Image key

    /// The key of a base image version.
    ///
    /// Every image row has an `imageKey` column, a base image too.
    /// It is the SHA-256 over the canonical JSON (RFC 8785) of what the build reads: the base
    /// definition, the agent, its pinned version, install script and verify command, the OS
    /// image's SHA-256, the guest binary's SHA-256, the unit file's SHA-256, the SHA-256 of each
    /// seed template, the pinned downloads, the disk size and the step format version. Packages
    /// from the Ubuntu archive are not in it, which is why a base build never reuses a version by
    /// its key.
    public func baseImageKey(_ request: BaseBuildRequest, download: OSImageDownload)
        throws(AviaryError) -> String
    {
        guard ContentHash.isSHA256Hex(download.sha256) else {
            throw AviaryError(.internal, message: "The OS image SHA-256 is not valid.")
        }
        var document = try recipe(request)
        document["osImage"] = .string(download.image)
        document["osImageSHA256"] = .string(download.sha256)
        return try CanonicalJSON.hash(.object(document))
    }

    /// The digest of the key's parts without the OS image. A base records it in
    /// its manifest, so a Mac with no verified OS image on disk can still tell that the base was
    /// built from another recipe.
    public func recipeDigest(_ request: BaseBuildRequest) throws(AviaryError) -> String {
        try CanonicalJSON.hash(.object(recipe(request)))
    }

    /// The parts of the key that this app alone decides.
    private func recipe(_ request: BaseBuildRequest) throws(AviaryError) -> [String: JSONValue] {
        guard let disk = JSONValue(exactly: request.diskBytes) else {
            throw AviaryError(.internal, message: "The disk size is too large.")
        }
        let agent = request.agent
        return [
            "kind": .string(ImageKind.base.rawValue),
            "baseDefinition": .string(request.baseDefinition),
            "agentId": .string(agent.id),
            "agentVersion": .string(agent.install.version),
            "agentInstallScript": .string(agent.install.script),
            "agentVerify": .string(agent.install.verify),
            "guestBinarySHA256": .string(guest.sha256),
            "guestUnitSHA256": .string(try GuestBinary.sha256OfFile(at: resources.guestUnit)),
            "seedTemplates": .object(try templateDigests()),
            "pins": try pins(agentId: agent.id),
            "diskBytes": disk,
            "stepFormatVersion": .number(Double(StepFormat.version)),
        ]
    }

    /// The pinned downloads of the image builder, written from its `pins.go` (`seed.PinsFile`).
    static let pinsFileName = "pins.json"

    /// The shared pins and those of `agentId`, so a new pin of one agent leaves the images of
    /// the others current.
    private func pins(agentId: String) throws(AviaryError) -> JSONValue {
        let url = resources.cloudInitTemplates.appendingPathComponent(Self.pinsFileName)
        guard let data = try? LiveImageFileRead.regularFile(url, limit: 1 << 20),
            case .object(let all) = try? JSONDecoder().decode(JSONValueReader.self, from: data)
                .value,
            let shared = all["shared"], case .object(let agents) = all["agents"],
            let own = agents[agentId]
        else {
            throw AviaryError(
                .notFound,
                message: "The app holds no readable \(Self.pinsFileName) with \(agentId).")
        }
        return .object(["shared": shared, "agent": own])
    }

    /// The SHA-256 of every file in the templates folder, by name. The pins are read by `pins`.
    private func templateDigests() throws(AviaryError) -> [String: JSONValue] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(
                atPath: resources.cloudInitTemplates.path)
        } catch {
            throw AviaryError(
                .notFound, message: "Aviary could not list the seed templates: \(error)")
        }
        var out: [String: JSONValue] = [:]
        for name in names.sorted() where !name.hasPrefix(".") && name != Self.pinsFileName {
            let url = resources.cloudInitTemplates.appendingPathComponent(name)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            out[name] = .string(try GuestBinary.sha256OfFile(at: url))
        }
        guard !out.isEmpty else {
            throw AviaryError(.notFound, message: "The app holds no seed templates.")
        }
        return out
    }

    // MARK: Retention and cleanup

    /// Base retention after a build that made a version: a base version is kept
    /// while it is current or a current Golden Image or a VM that has not stopped uses it.
    /// Returns the deleted versions.
    @discardableResult
    public func applyRetention(_ line: ImageLine) async -> [String] {
        let driver = self.driver
        var deleted: [String] = []
        do {
            let (bases, images, vms) = try await driver.read("read the base versions") { db in
                (
                    try db.images(in: line),
                    try Image.fetchAll(db, sql: "SELECT * FROM images WHERE kind = 'project'"),
                    try db.vmsLeftRunning()
                )
            }
            let plan = Retention.baseImages(bases, images: images, vms: vms)
            for id in plan.delete {
                guard let image = bases.first(where: { $0.id == id }) else { continue }
                // A version made current again, or taken into use, after the rows above were
                // read is not marked, so it is kept.
                let marked = try await driver.write("mark \(id) for deletion") { db -> Bool in
                    let used =
                        try Int.fetchOne(
                            db,
                            sql: """
                                SELECT COUNT(*) FROM images
                                WHERE kind = 'project' AND current = 1 AND state <> 'deleting'
                                  AND baseImageId = ?
                                """, arguments: [id]) ?? 0
                    let running =
                        try Int.fetchOne(
                            db,
                            sql:
                                "SELECT COUNT(*) FROM vms WHERE state <> 'stopped' AND imageId = ?",
                            arguments: [id]) ?? 0
                    // A build that waits in the queue or runs clones its base at its turn, so
                    // the base it was resolved with stays while the build has not ended.
                    guard used == 0, running == 0, !driver.isSourceInUse(id) else { return false }
                    // A base build may end beside runs. A run records its image
                    // before its VM clones the disk, and keeps it while it is active. A run that
                    // is active with no image recorded yet may have chosen this version and not
                    // cloned it: nothing is deleted then. The next base build's retention
                    // deletes what is left.
                    guard try Self.activeRunsHold(db, id) == false else { return false }
                    try db.execute(
                        sql: """
                            UPDATE images SET state = 'deleting', current = 0
                            WHERE id = ? AND current = 0
                            """,
                        arguments: [id])
                    return db.changesCount > 0
                }
                guard marked else { continue }
                try driver.store.deleteVersionFolder(of: image)
                // Spec is silent on the row of a deleted version: it goes with its folder.
                try await driver.write("delete the row of \(id)") { db in
                    try db.execute(sql: "DELETE FROM images WHERE id = ?", arguments: [id])
                }
                deleted.append(id)
            }
        } catch {
            driver.notes("Base retention for \(BuildDriver.describe(line)) stopped: \(error)")
        }
        return deleted
    }

    /// True when an active run (queued, starting, running or paused) records version `id` as
    /// its image, or has no image recorded yet and so may be about to clone any version.
    static func activeRunsHold(_ db: GRDB.Database, _ id: String) throws -> Bool {
        let count =
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM runs
                    WHERE state IN ('queued', 'starting', 'running', 'paused')
                      AND (imageId IS NULL OR imageId = ?)
                    """, arguments: [id]) ?? 0
        return count > 0
    }

    /// Base retention for every base line that has a version. A build that a run
    /// start began ends while that run is still active with no image, so its retention keeps
    /// the old version; this runs again once the hold is gone: when a run ends and when `serve`
    /// starts. It never removes a version a run or a VM uses. Returns the deleted versions.
    @discardableResult
    public func applyRetentionToAllLines() async -> [String] {
        let lines: [ImageLine]
        do {
            lines = try await driver.read("read the base lines") { db in
                try Image.fetchAll(db, sql: "SELECT * FROM images WHERE kind = 'base'")
                    .compactMap { image -> ImageLine? in
                        guard let definition = image.baseDefinition, let agentId = image.agentId
                        else { return nil }
                        return .base(
                            baseDefinition: definition, agentId: agentId,
                            guest: image.guest)
                    }
            }
        } catch {
            driver.notes("Base retention could not read the base lines: \(error)")
            return []
        }
        var deleted: [String] = []
        var seen = Set<String>()
        for line in lines
        where seen.insert("\(line.baseDefinition ?? "")|\(line.agentId)|\(line.guest)").inserted {
            deleted += await applyRetention(line)
        }
        return deleted
    }

    /// Deletes the staging folders that are proven abandoned: those of builds recorded as
    /// ended, and those with no build row at all. A base build records its row before it makes
    /// its folder, so a folder with no row is what a daemon death left. A folder whose row
    /// cannot be read stays. First ends the image builders a dead daemon left running, so no
    /// orphan still writes into a folder about to go (or into `downloads/`). Returns the
    /// deleted folders' names.
    @discardableResult
    public func sweepStaging() async -> [String] {
        for pid in await tool.endOrphans() {
            driver.notes(
                "Ended the image builder \(pid), which a stopped aviaryd had left running.")
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path)) ?? []
        var deleted: [String] = []
        for name in names.sorted() {
            // Spec is silent on a folder whose name is not a build id: it is not Aviary's.
            guard let id = BuildID(rawValue: name) else { continue }
            let build: ImageBuild?
            do {
                build = try await driver.read("read build \(name)") { db in
                    try db.imageBuild(id: name)
                }
            } catch {
                // Only a read that succeeds can show a folder is abandoned.
                driver.notes(
                    "The staging folder \(name) stays: its build could not be read "
                        + "(\(error.message)).")
                continue
            }
            if let build, build.state == .queued || build.state == .running {
                continue
            }
            do {
                try DiskOps.deleteFolder(at: stagingFolder(id))
                deleted.append(name)
            } catch {
                driver.notes("The staging folder \(name) could not be deleted: \(error.message)")
            }
        }
        return deleted
    }

    private static func makeFolder(_ url: URL) throws(AviaryError) {
        guard mkdir(url.path, 0o700) == 0 || errno == EEXIST else {
            throw AviaryError(
                .internal,
                message: "Aviary could not create \(url.lastPathComponent): "
                    + "\(String(cString: strerror(errno))).")
        }
    }
}

/// The log of a base build's preparation, kept as the build's log when it ends there.
final class PreparationLog: Sendable {
    private let content = Mutex(Data())
    private let now: @Sendable () -> EpochMicroseconds

    init(now: @escaping @Sendable () -> EpochMicroseconds) {
        self.now = now
    }

    func add(_ text: String) {
        let time = now()
        content.withLock { $0 = BuildLog.appending(text, to: $0, time: time) }
    }

    var data: Data { content.withLock { $0 } }
}
