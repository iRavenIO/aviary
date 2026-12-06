import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryVM
import Darwin
import Foundation
import Synchronization

// The foreground build mode of aviaryd (plan task 19, ruling Q2).
//
// In M1 there is no XPC service yet, so `aviary image build` starts aviaryd as a child with
// `image build --project <folder>`. aviaryd loads the configuration, takes the lock of its data
// folder (ruling R4), recovers what a dead daemon left (spec 6.4), runs one build and exits.
// Its standard output is the build log as it is written; its standard error carries the
// messages. Its exit status is one of spec 14.2. M2 replaces this seam with XPC, so it stays
// small: the arguments, the two output streams and the exit status.
//
// The tests in Tests/ (target AviarydTests) reach this file with `@testable import aviaryd`.

// MARK: Exit statuses

/// The exit statuses of aviaryd's foreground mode: those of spec 14.2, so the command can pass
/// them on unchanged.
enum DaemonExit {
    static let success: Int32 = 0
    /// Wrong usage (spec 14.2: 64).
    static let usage: Int32 = 64
    /// The image cannot be built (spec 14.2: 69).
    static let imageNotBuilt: Int32 = 69
    /// An internal error (spec 14.2: 70).
    static let failure: Int32 = 70
    /// The daemon is unavailable (spec 14.2: 75): another aviaryd holds the data folder.
    static let unavailable: Int32 = 75
    /// Invalid configuration (spec 14.2: 78).
    static let configInvalid: Int32 = 78

    /// The status for a build that could not start or run because of `error`.
    // Spec is silent on how each error maps. A missing base image, a refused build (free space,
    // the Release refusal of the image builder) and a failed build are "the image can't be
    // built", 69; invalid configuration is 78; anything else, a file missing from the app
    // included, is an internal error, 70.
    static func of(_ error: AviaryError) -> Int32 {
        switch error.code {
        case .configInvalid: return configInvalid
        case .imageMissing, .imageBuildFailed, .capacity, .invalidState: return imageNotBuilt
        default: return failure
        }
    }
}

/// The version aviaryd prints and stamps into the guest version (Q12).
enum DaemonVersion {
    // Spec is silent on where the daemon reads its version in M1. It is the app's
    // MARKETING_VERSION of project.yml, the value the CLI prints too.
    static let app = "0.0.0"
}

// MARK: Arguments

/// What aviaryd was asked to do.
enum ForegroundCommand: Sendable, Equatable {
    case version
    case help
    /// `aviaryd image build --project <path> [--agent <id>]`.
    case imageBuild(project: String, agent: String, options: ForegroundOptions)
    /// `aviaryd base build [--agent <id>]`.
    case baseBuild(agent: String, options: ForegroundOptions)
    /// `aviaryd serve`: the XPC service (M2 plan task 14).
    case serve(options: ForegroundOptions)
}

/// The options that replace the roots and the app's files. They exist only in Debug builds.
struct ForegroundOptions: Sendable, Equatable {
    /// `--root`: the configuration root in place of `~/.aviary`.
    var configRoot: String?
    /// `--data-root`: the data folder in place of the one `storage.root` names.
    var dataRoot: String?
    /// `--guest-binary`: the Linux guest in place of the app's.
    var guestBinary: String?
    /// `--app-contents`: a folder laid out like the app's `Contents` folder.
    var appContents: String?

    init(
        configRoot: String? = nil, dataRoot: String? = nil, guestBinary: String? = nil,
        appContents: String? = nil
    ) {
        self.configRoot = configRoot
        self.dataRoot = dataRoot
        self.guestBinary = guestBinary
        self.appContents = appContents
    }
}

/// A command line aviaryd refuses, with the reason.
struct ForegroundUsageError: Error, Equatable {
    var message: String
}

/// The parser of aviaryd's command line. aviaryd has no argument library, so this is a small
/// hand-written one: words, `--name value` and `--name=value`.
enum ForegroundArguments {
    /// The agent `--agent` names when it is left out (ADR 0006).
    static let firstVersionAgent = "claude-code"
    /// The agents `--agent` accepts: every bundled definition (amendment C59).
    static let bundledAgents = V1Defaults.bundledAgentIDs

    /// True in a Debug build: only then are the root and file options accepted.
    static var debugOptionsAllowed: Bool {
        #if DEBUG
            return true
        #else
            return false
        #endif
    }

    /// The options only a Debug build takes.
    static let debugOptionNames = ["--root", "--data-root", "--guest-binary", "--app-contents"]

    static let usage = """
        usage: aviaryd image build --project <path> [--agent \(bundledAgents.joined(separator: "|"))]
               aviaryd base build [--agent \(bundledAgents.joined(separator: "|"))]
               aviaryd serve
               aviaryd --version
        """

    static let debugUsage =
        "Debug builds also take --root <dir>, --data-root <dir>, --guest-binary <file> and "
        + "--app-contents <dir>."

    /// Parses `arguments` (without the program name). `allowsDebugOptions` is the build's own
    /// setting; tests pass false to see a Release build's refusal.
    static func parse(
        _ arguments: [String], allowsDebugOptions: Bool = debugOptionsAllowed
    ) throws(ForegroundUsageError) -> ForegroundCommand {
        guard let first = arguments.first else {
            throw ForegroundUsageError(message: "aviaryd needs a command.")
        }
        switch first {
        case "--version", "version":
            guard arguments.count == 1 else { throw unexpected(arguments[1]) }
            return .version
        case "--help", "-h", "help":
            return .help
        default:
            break
        }
        if first == "serve" {
            let values = try options(
                Array(arguments.dropFirst()), allowed: [], allowsDebugOptions)
            return .serve(options: debugOptions(values))
        }
        guard arguments.count >= 2 else {
            throw ForegroundUsageError(message: "Unknown command \"\(first)\".")
        }
        let words = (first, arguments[1])
        let rest = Array(arguments.dropFirst(2))
        switch words {
        case ("image", "build"):
            var values = try options(rest, allowed: ["--project", "--agent"], allowsDebugOptions)
            guard let project = values.removeValue(forKey: "--project"), !project.isEmpty else {
                throw ForegroundUsageError(message: "image build needs --project <path>.")
            }
            let agent = try agent(values.removeValue(forKey: "--agent"))
            return .imageBuild(project: project, agent: agent, options: debugOptions(values))
        case ("base", "build"):
            var values = try options(rest, allowed: ["--agent"], allowsDebugOptions)
            let agent = try agent(values.removeValue(forKey: "--agent"))
            return .baseBuild(agent: agent, options: debugOptions(values))
        default:
            throw ForegroundUsageError(message: "Unknown command \"\(first) \(arguments[1])\".")
        }
    }

    private static func unexpected(_ word: String) -> ForegroundUsageError {
        ForegroundUsageError(message: "Unexpected argument \"\(word)\".")
    }

    /// The options in `words`, each at most once.
    private static func options(
        _ words: [String], allowed: Set<String>, _ allowsDebugOptions: Bool
    ) throws(ForegroundUsageError) -> [String: String] {
        var known = allowed
        let debug = Set(debugOptionNames)
        if allowsDebugOptions { known.formUnion(debug) }
        var values: [String: String] = [:]
        var index = 0
        while index < words.count {
            let word = words[index]
            guard word.hasPrefix("--") else { throw unexpected(word) }
            var name = word
            var value: String?
            if let equals = word.firstIndex(of: "=") {
                name = String(word[..<equals])
                value = String(word[word.index(after: equals)...])
            }
            guard known.contains(name) else {
                if debug.contains(name) {
                    throw ForegroundUsageError(
                        message: "\(name) exists only in Debug builds of aviaryd.")
                }
                throw ForegroundUsageError(message: "Unknown option \(name).")
            }
            if value == nil {
                index += 1
                guard index < words.count, !words[index].hasPrefix("--") else {
                    throw ForegroundUsageError(message: "\(name) needs a value.")
                }
                value = words[index]
            }
            guard values[name] == nil else {
                throw ForegroundUsageError(message: "\(name) is given twice.")
            }
            values[name] = value
            index += 1
        }
        return values
    }

    private static func agent(_ value: String?) throws(ForegroundUsageError) -> String {
        let id = value ?? firstVersionAgent
        guard bundledAgents.contains(id) else {
            throw ForegroundUsageError(
                message: "--agent \(id) is not available in this version of Aviary; only "
                    + "\(bundledAgents.joined(separator: " and ")) are.")
        }
        return id
    }

    private static func debugOptions(_ values: [String: String]) -> ForegroundOptions {
        ForegroundOptions(
            configRoot: values["--root"], dataRoot: values["--data-root"],
            guestBinary: values["--guest-binary"], appContents: values["--app-contents"])
    }
}

// MARK: Output

/// aviaryd's two output streams. Standard output carries the build log, standard error the
/// messages.
struct DaemonOutput: Sendable {
    var writeOutput: @Sendable (Data) -> Void
    var writeError: @Sendable (Data) -> Void

    func print(_ text: String) {
        writeOutput(Data((text + "\n").utf8))
    }

    func printError(_ text: String) {
        writeError(Data((text + "\n").utf8))
    }

    /// The process's own streams. A write to a closed pipe is dropped: the command that
    /// started aviaryd may be gone, and the build must still end cleanly (SIGPIPE is ignored in
    /// `main.swift`).
    static let live = DaemonOutput(
        writeOutput: { writeAll($0, to: STDOUT_FILENO) },
        writeError: { writeAll($0, to: STDERR_FILENO) })

    private static func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var left = raw.count
            while left > 0 {
                let written = Darwin.write(fd, pointer, left)
                if written < 0 {
                    if errno == EINTR { continue }
                    return
                }
                left -= written
                pointer += written
            }
        }
    }
}

// MARK: Lock

/// The lock of ruling R4: one aviaryd per data folder.
///
/// It is an advisory `flock` on `aviaryd.lock` in the data folder. The kernel drops it when the
/// process ends, however it ends, so a dead daemon never leaves a stale lock. The file holds
/// the process id of the holder, for the message of a second aviaryd. Two locks taken in one
/// process also exclude each other, because `flock` belongs to the open file.
final class DataFolderLock: Sendable {
    // Spec is silent on the lock's name and place; it sits at the top of the data folder.
    static let fileName = "aviaryd.lock"

    /// What an attempt gave.
    enum Attempt: Sendable {
        case acquired(DataFolderLock)
        /// Another aviaryd holds the folder; its process id when the file names one.
        case busy(holder: Int32?)
    }

    let url: URL
    private let descriptor: Mutex<Int32>

    private init(url: URL, descriptor: Int32) {
        self.url = url
        self.descriptor = Mutex(descriptor)
    }

    deinit {
        release()
    }

    /// Takes the lock of the data folder at `root`, without waiting.
    static func acquire(in root: URL, pid: Int32 = getpid()) throws(AviaryError) -> Attempt {
        let url = root.appendingPathComponent(fileName, isDirectory: false)
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw AviaryError(
                .internal,
                message: "aviaryd could not open its lock file \(url.path): "
                    + "\(String(cString: strerror(errno))).")
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw AviaryError(
                .internal, message: "The lock file \(url.path) is not a regular file.")
        }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            let failure = errno
            if failure == EWOULDBLOCK {
                let holder = readHolder(fd)
                close(fd)
                return .busy(holder: holder)
            }
            close(fd)
            throw AviaryError(
                .internal,
                message:
                    "aviaryd could not lock \(url.path): \(String(cString: strerror(failure))).")
        }
        let text = Array("\(pid)\n".utf8)
        _ = ftruncate(fd, 0)
        _ = text.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        return .acquired(DataFolderLock(url: url, descriptor: fd))
    }

    /// Gives the lock up. Later calls do nothing. The file stays, so no second aviaryd can
    /// lock a file that is about to be removed.
    func release() {
        descriptor.withLock { fd in
            guard fd >= 0 else { return }
            close(fd)
            fd = -1
        }
    }

    private static func readHolder(_ fd: Int32) -> Int32? {
        var buffer = [UInt8](repeating: 0, count: 32)
        let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard count > 0 else { return nil }
        let text = String(decoding: buffer.prefix(count), as: UTF8.self)
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The words of a second aviaryd.
    static func busyMessage(root: URL, holder: Int32?) -> String {
        let process = holder.map { " (process \($0))" } ?? ""
        return "aviaryd is already running for the data folder \(root.path)\(process). Wait "
            + "until its build ends, then try again."
    }
}

// MARK: Daemon log

/// `logs/aviaryd.log` of spec 13.9: 10 MB per file, 5 files.
///
/// Writing is best effort: a log that cannot be written never stops a build.
final class DaemonLog: Sendable {
    static let fileName = "aviaryd.log"
    /// Spec 13.9: 10 MB per file.
    static let maxFileBytes = 10 * 1000 * 1000
    /// Spec 13.9: 5 files.
    static let fileCount = 5

    let folder: URL
    private let maxBytes: Int
    private let count: Int
    private let now: @Sendable () -> EpochMicroseconds
    private let state: Mutex<(fd: Int32, size: Int)>

    var url: URL { folder.appendingPathComponent(Self.fileName, isDirectory: false) }

    /// The log in `folder`, normally the data folder's `logs/`.
    // Spec is silent on the names of the older files: `aviaryd.log.1` is the newest of them,
    // `aviaryd.log.4` the oldest.
    init(
        folder: URL, maxFileBytes: Int = DaemonLog.maxFileBytes,
        fileCount: Int = DaemonLog.fileCount,
        now: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds }
    ) {
        self.folder = folder
        self.maxBytes = maxFileBytes
        self.count = max(1, fileCount)
        self.now = now
        self.state = Mutex((fd: -1, size: 0))
    }

    deinit {
        state.withLock { state in
            if state.fd >= 0 { close(state.fd) }
        }
    }

    /// The path of the file `index` places back: 0 is `aviaryd.log`.
    func fileURL(_ index: Int) -> URL {
        index == 0 ? url : folder.appendingPathComponent("\(Self.fileName).\(index)")
    }

    /// Appends one line with its time.
    func write(_ text: String) {
        let line = Array("\(ConsoleLine.timestamp(now())) \(text)\n".utf8)
        state.withLock { state in
            if state.fd < 0 { open(&state) }
            if state.fd >= 0, state.size > 0, state.size + line.count > maxBytes {
                rotate(&state)
            }
            guard state.fd >= 0 else { return }
            let written = line.withUnsafeBytes { Darwin.write(state.fd, $0.baseAddress, $0.count) }
            if written > 0 { state.size += written }
        }
    }

    private func open(_ state: inout (fd: Int32, size: Int)) {
        let fd = Darwin.open(
            url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        var info = stat()
        state = (fd: fd, size: fstat(fd, &info) == 0 ? Int(info.st_size) : 0)
    }

    private func rotate(_ state: inout (fd: Int32, size: Int)) {
        close(state.fd)
        state = (fd: -1, size: 0)
        if count == 1 {
            unlink(url.path)
        } else {
            for index in stride(from: count - 2, through: 0, by: -1) {
                rename(fileURL(index).path, fileURL(index + 1).path)
            }
        }
        open(&state)
    }
}

// MARK: Services

/// What the foreground mode needs from the rest of aviaryd. `LiveForegroundServices` is the
/// real one; tests use a fake that records the order of the calls.
protocol ForegroundServices: Sendable {
    /// Marks the VMs a dead daemon left as stopped (spec 6.4). Returns their ids.
    func recoverVMs() async throws(AviaryError) -> [String]
    /// Marks the builds a dead daemon left as failed (spec 6.4, Q15). Returns their ids.
    func recoverBuilds() async throws(AviaryError) -> [String]
    /// Deletes the staging folders of base builds that no longer run. Returns their names.
    func sweepStaging() async -> [String]
    /// Builds a project's Golden Image, writing its log to standard output as it grows.
    func buildGolden(_ request: GoldenBuildRequest) async throws(AviaryError)
        -> GoldenBuildOutcome
    /// Builds a base image, writing its log to standard output as it grows.
    func buildBase(_ request: BaseBuildRequest) async throws(AviaryError) -> BaseBuildOutcome
    /// Closes the database.
    func close() async
}

/// What the services are made from, once the data folder is locked.
struct ForegroundSetup: Sendable {
    var folder: DataFolder
    var resources: BaseImageResources
    var config: EffectiveConfig
    var output: DaemonOutput
    var log: DaemonLog
}

/// Makes the services. Throws when the database or a file of the app cannot be opened.
typealias ForegroundServicesFactory =
    @Sendable (ForegroundSetup) async throws(AviaryError) -> any ForegroundServices

/// What the foreground mode reads from outside its arguments.
struct DaemonEnvironment: Sendable {
    var homeDirectory: String
    var currentDirectory: String
    var physicalMemory: UInt64
    /// The `Contents` folder of the app this aviaryd runs from, or nil outside the app.
    var appContents: URL?
    var output: DaemonOutput

    /// This process's environment.
    static func live() -> DaemonEnvironment {
        DaemonEnvironment(
            homeDirectory: NSHomeDirectory(),
            currentDirectory: FileManager.default.currentDirectoryPath,
            physicalMemory: ProcessInfo.processInfo.physicalMemory,
            appContents: Bundle.main.executableURL.flatMap(appContents(ofExecutable:)),
            output: .live)
    }

    /// `Contents` of the app, for aviaryd at `Contents/MacOS/aviaryd` (spec 15.4).
    static func appContents(ofExecutable executable: URL) -> URL? {
        let folder = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        guard folder.lastPathComponent == "MacOS" else { return nil }
        let contents = folder.deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents" else { return nil }
        return contents
    }

    /// `path` made absolute against the current folder, `~` expanded.
    func absolutePath(_ path: String) -> String {
        var text = path
        if text == "~" {
            text = homeDirectory
        } else if text.hasPrefix("~/") {
            text = homeDirectory + text.dropFirst()
        } else if !text.hasPrefix("/") {
            text = currentDirectory + "/" + text
        }
        return URL(fileURLWithPath: text).standardized.path
    }
}

// MARK: Plan

/// The requests a build is made of, as pure functions of the configuration.
enum ForegroundPlan {
    /// The Golden Image request of the project `resolved` holds.
    ///
    /// GI-14: a Project file with no `image` section uses the base image, so `image` is nil.
    static func goldenRequest(
        _ resolved: RunConfigResolver.Resolved, folder: String, agent: AgentDefinition
    ) throws(AviaryError) -> GoldenBuildRequest {
        guard let project = resolved.project, let projectID = project.projectID else {
            throw AviaryError(.notFound, message: "No project is recorded for \(folder).")
        }
        let config = resolved.config
        let root = project.document?.root
        // Spec is silent on what "no image section" means in a file that writes `image:` with
        // no keys. Image keys exist only at the Project level (spec 13.4), so the Project
        // file's own `image` key decides: with it there is an image to build.
        let hasImage = root?["image"] != nil
        let image: EffectiveImage? = hasImage ? try EffectiveImage(config) : nil
        let settings = ImageSettings(config.settings.images)
        return GoldenBuildRequest(
            projectId: projectID, agent: agent,
            projectPath: project.recordedProjectPath ?? folder, image: image,
            configSchema: root?["schema"]?.int ?? 1, configHash: config.configHash,
            trigger: .manual, keepVM: config.settings.advanced?.keepVM ?? false,
            keepVersions: settings.keepVersions)
    }

    /// The base image request of `agent`.
    static func baseRequest(_ config: EffectiveConfig, agent: AgentDefinition) -> BaseBuildRequest {
        BaseBuildRequest(
            agent: agent, trigger: .manual, keepVM: config.settings.advanced?.keepVM ?? false)
    }

    /// The memory budget's share of physical memory: `vm.memoryBudgetPercent` (spec 8.11).
    static func memoryFraction(_ config: EffectiveConfig) -> Double {
        guard let percent = config.settings.vm?.memoryBudgetPercent, percent > 0, percent <= 100
        else { return MemoryBudget.defaultFraction }
        return Double(percent) / 100
    }
}

// MARK: Runner

/// One run of aviaryd in the foreground: parse, configure, lock, recover, sweep, build.
struct ForegroundRunner: Sendable {
    let environment: DaemonEnvironment
    let makeServices: ForegroundServicesFactory
    /// The Debug options are accepted; false only in a Release build or a test of one.
    var allowsDebugOptions: Bool = ForegroundArguments.debugOptionsAllowed
    /// What `serve` needs from outside; tests replace it (task 14).
    var serveEnvironment: ServeEnvironment = .live

    var output: DaemonOutput { environment.output }

    /// Runs `arguments` (without the program name) and returns the exit status. Cancelling the
    /// task cancels the build, which then ends as cancelled.
    func run(_ arguments: [String]) async -> Int32 {
        let command: ForegroundCommand
        do throws(ForegroundUsageError) {
            command = try ForegroundArguments.parse(
                arguments, allowsDebugOptions: allowsDebugOptions)
        } catch {
            output.printError("error: \(error.message)")
            output.printError(usageText)
            return DaemonExit.usage
        }
        switch command {
        case .version:
            output.print("aviaryd \(DaemonVersion.app)")
            return DaemonExit.success
        case .help:
            output.print(usageText)
            return DaemonExit.success
        case .imageBuild(let project, let agent, let options):
            return await build(project: project, agent: agent, options: options)
        case .baseBuild(let agent, let options):
            return await build(project: nil, agent: agent, options: options)
        case .serve(let options):
            return await serve(options: options)
        }
    }

    private var usageText: String {
        allowsDebugOptions
            ? ForegroundArguments.usage + "\n" + ForegroundArguments.debugUsage
            : ForegroundArguments.usage
    }

    /// A Golden Image build of the project at `project`, or a base build when it is nil.
    private func build(project: String?, agent agentID: String, options: ForegroundOptions)
        async -> Int32
    {
        // 1. The configuration, which also names the data folder (storage.root).
        let folderPath = project.map(environment.absolutePath)
        let resolved: RunConfigResolver.Resolved
        do throws(AviaryError) {
            resolved = try loadConfiguration(options: options, projectFolder: folderPath)
        } catch {
            if error.code == .notFound, let folderPath {
                output.printError("error: No project is recorded for \(folderPath).")
                return DaemonExit.usage
            }
            return fail(error)
        }

        // 2. The app's files and the request, before anything on disk changes.
        let resources: BaseImageResources
        let job: Job
        do throws(AviaryError) {
            resources = try self.resources(options)
            let agent = try loadAgent(agentID, from: resources)
            if let folderPath {
                job = .golden(
                    try ForegroundPlan.goldenRequest(resolved, folder: folderPath, agent: agent))
            } else {
                job = .base(ForegroundPlan.baseRequest(resolved.config, agent: agent))
            }
        } catch {
            return fail(error)
        }

        // 3. The data folder and its lock (R4).
        let folder: DataFolder
        let lock: DataFolderLock
        do throws(AviaryError) {
            folder = try openDataFolder(options: options, config: resolved.config)
            switch try DataFolderLock.acquire(in: folder.root) {
            case .acquired(let held):
                lock = held
            case .busy(let holder):
                output.printError(
                    "error: " + DataFolderLock.busyMessage(root: folder.root, holder: holder))
                return DaemonExit.unavailable
            }
        } catch {
            return fail(error)
        }
        defer { lock.release() }

        let log = DaemonLog(folder: folder.logs)
        log.write("aviaryd \(DaemonVersion.app) started in the foreground, process \(getpid()).")
        let services: any ForegroundServices
        do throws(AviaryError) {
            services = try await makeServices(
                ForegroundSetup(
                    folder: folder, resources: resources, config: resolved.config,
                    output: output, log: log))
        } catch {
            log.write("Start-up failed: \(error.message)")
            return fail(error)
        }

        let status = await run(job, services: services, log: log)
        await services.close()
        log.write("aviaryd ended with status \(status).")
        return status
    }

    private enum Job {
        case golden(GoldenBuildRequest)
        case base(BaseBuildRequest)
    }

    /// Steps 4 and 5: recover, sweep, then build. A failed recovery stops before the build, so
    /// a build never runs beside what a dead daemon left.
    private func run(_ job: Job, services: any ForegroundServices, log: DaemonLog) async
        -> Int32
    {
        do throws(AviaryError) {
            for id in try await services.recoverVMs() {
                note("The VM \(id), left by an aviaryd that stopped, is marked stopped.", log)
            }
            for id in try await services.recoverBuilds() {
                note(
                    "The build \(id), cut by an aviaryd that stopped, is marked failed "
                        + "(\(BuildDriver.interruptedReason)).", log)
            }
        } catch {
            log.write("Recovery failed: \(error.message)")
            output.printError("error: Aviary could not recover after a stopped aviaryd.")
            return fail(error)
        }
        for name in await services.sweepStaging() {
            log.write("Deleted the staging folder \(name).")
        }
        if Task.isCancelled {
            output.printError("The build was cancelled before it started.")
            return DaemonExit.imageNotBuilt
        }

        do throws(AviaryError) {
            switch job {
            case .golden(let request):
                log.write("Golden Image build of project \(request.projectId) requested.")
                return report(try await services.buildGolden(request), log: log)
            case .base(let request):
                log.write("Base image build of \(request.agent.id) requested.")
                return report(try await services.buildBase(request), log: log)
            }
        } catch {
            log.write("The build could not run: \(error.message)")
            return fail(error)
        }
    }

    func note(_ text: String, _ log: DaemonLog) {
        log.write(text)
        output.printError(text)
    }

    // MARK: Results

    private func report(_ outcome: GoldenBuildOutcome, log: DaemonLog) -> Int32 {
        switch outcome {
        case .usesBase(let base):
            output.print(
                "The project has no image section, so its VMs use the base image \(base.id) "
                    + "(version \(base.version)). Nothing was built.")
            return DaemonExit.success
        case .reused(let image):
            output.print(reusedText(image))
            return DaemonExit.success
        case .built(let report):
            return self.report(report, log: log)
        }
    }

    private func report(_ outcome: BaseBuildOutcome, log: DaemonLog) -> Int32 {
        let status = report(outcome.report, log: log)
        if outcome.report.outcome == .built {
            output.print(
                "The build took \(outcome.durationMs / 1000) s"
                    + (outcome.diskBytes.map { " and uses \($0) bytes of disk" } ?? "") + ".")
        }
        return status
    }

    private func report(_ report: BuildReport, log: DaemonLog) -> Int32 {
        let id = report.buildId.rawValue
        log.write("Build \(id) ended: \(report.outcome.rawValue).")
        switch report.outcome {
        case .built:
            let image = report.image
            output.print(
                "Built version \(image.map { String($0.version) } ?? "?") "
                    + "(\(image?.id ?? "?")), digest \(image?.digest ?? "-"). It is current now.")
            return DaemonExit.success
        case .reused:
            output.print(report.image.map(reusedText) ?? "A version with the same key is current.")
            return DaemonExit.success
        case .failed:
            let step = report.failedStep.map { " at step \"\($0)\"" } ?? ""
            output.printError(
                "error: The build \(id) failed\(step)"
                    + (report.message.map { ": \($0)" } ?? "."))
            output.printError(
                "The previous version stays current. Read the log with: "
                    + "aviary image logs \(id)")
            return DaemonExit.imageNotBuilt
        case .cancelled:
            // Spec is silent on the status of a cancelled build: the image was not built, 69.
            output.printError("The build \(id) was cancelled. The previous version stays current.")
            return DaemonExit.imageNotBuilt
        }
    }

    private func reusedText(_ image: Image) -> String {
        "Version \(image.version) (\(image.id)) has the same image key and is current. Nothing "
            + "was built."
    }

    func fail(_ error: AviaryError) -> Int32 {
        output.printError("error: \(error.message)")
        if !error.diagnostics.isEmpty {
            output.printError(
                ConfigLoader.render(error.diagnostics, homeDirectory: environment.homeDirectory))
        }
        return DaemonExit.of(error)
    }

    // MARK: Start-up pieces

    func loadConfiguration(options: ForegroundOptions, projectFolder: String?)
        throws(AviaryError) -> RunConfigResolver.Resolved
    {
        let root =
            options.configRoot.map { ConfigRoot(path: environment.absolutePath($0)) }
            ?? ConfigRoot(homeDirectory: environment.homeDirectory)
        let loader = ConfigLoader(
            homeDirectory: environment.homeDirectory, root: root,
            fileSystem: LocalConfigFileSystem(), physicalMemory: environment.physicalMemory,
            clock: { Date() })
        return try RunConfigResolver(loader: loader).resolve(
            loader.load(), projectFolder: projectFolder)
    }

    func resources(_ options: ForegroundOptions) throws(AviaryError) -> BaseImageResources {
        let contents = options.appContents.map {
            URL(fileURLWithPath: environment.absolutePath($0), isDirectory: true)
        }
        guard let contents = contents ?? environment.appContents else {
            throw AviaryError(
                .internal,
                message: "aviaryd runs outside the Aviary app, so it cannot find the guest "
                    + "binary and the agent definitions.")
        }
        var resources = BaseImageResources(bundleContents: contents)
        if let guest = options.guestBinary {
            resources.guestBinary = URL(fileURLWithPath: environment.absolutePath(guest))
        }
        return resources
    }

    func loadAgent(_ id: String, from resources: BaseImageResources)
        throws(AviaryError) -> AgentDefinition
    {
        try resources.definition(id)
    }

    func openDataFolder(options: ForegroundOptions, config: EffectiveConfig)
        throws(AviaryError) -> DataFolder
    {
        let storageRoot =
            options.dataRoot.map(environment.absolutePath)
            ?? config.settings.storage?.root
        do {
            return try DataFolder.open(
                home: URL(fileURLWithPath: environment.homeDirectory, isDirectory: true),
                storageRoot: storageRoot)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The data folder could not be opened: \(error)")
        }
    }
}

// MARK: Following the log

/// Writes a build's log to standard output while the build runs: whole lines of the live file
/// under `images/.building/<build-id>/`, then the rest from the stored log once it ends (R9).
///
/// The build to follow is the newest build of its line that did not exist when the tail
/// started. The lock (R4) means no other build of this data folder starts meanwhile.
actor BuildLogTail {
    let line: ImageLine
    let folder: DataFolder
    let database: AviaryDatabase
    let output: DaemonOutput
    private let known: Set<String>
    private(set) var following: String?
    private(set) var offset = 0

    private init(
        line: ImageLine, folder: DataFolder, database: AviaryDatabase, output: DaemonOutput,
        known: Set<String>
    ) {
        self.line = line
        self.folder = folder
        self.database = database
        self.output = output
        self.known = known
    }

    /// A tail of `line` that ignores every build recorded now.
    static func start(
        line: ImageLine, folder: DataFolder, database: AviaryDatabase, output: DaemonOutput
    ) async throws(AviaryError) -> BuildLogTail {
        let ids: [String]
        do {
            ids = try await database.read { db in try db.imageBuilds(in: line).map(\.id) }
        } catch {
            throw AviaryError(.internal, message: "aviaryd could not read the builds: \(error)")
        }
        return BuildLogTail(
            line: line, folder: folder, database: database, output: output, known: Set(ids))
    }

    /// One look: writes the new whole lines of the new build's live log.
    func poll() async {
        let line = self.line
        guard
            let builds = try? await database.read({ db in try db.imageBuilds(in: line) }),
            let newest = builds.map(\.id).filter({ !known.contains($0) }).max(),
            let id = BuildID(rawValue: newest)
        else { return }
        if following != newest {
            following = newest
            offset = 0
        }
        let url = folder.buildFolder(id).appendingPathComponent(BuildLog.fileName)
        guard let data = try? Data(contentsOf: url), data.count > offset else { return }
        let chunk = data.subdata(in: offset..<data.count)
        // Only whole lines while the build runs, so no character is cut.
        guard let cut = chunk.lastIndex(of: 0x0A) else { return }
        let whole = chunk.prefix(through: cut)
        offset += whole.count
        output.writeOutput(Data(whole))
    }

    /// After the build ended: writes what the stored log holds beyond what was written.
    func finish(_ report: BuildReport) async {
        if following != report.buildId.rawValue {
            following = report.buildId.rawValue
            offset = 0
        }
        guard let hash = report.logBlob,
            let data = try? BlobStore(folder: folder).get(hash: hash)
        else {
            output.printError("note: the log of build \(report.buildId.rawValue) was not stored.")
            return
        }
        // The stored log is the live file plus the notes written after it closed.
        if data.count > offset {
            output.writeOutput(data.subdata(in: offset..<data.count))
            offset = data.count
        }
    }
}

// MARK: Live services

/// The services of a real aviaryd: the database, the VM manager, the build driver and the two
/// builders, over the locked data folder.
final class LiveForegroundServices: ForegroundServices {
    /// How often the live log is read.
    static let pollInterval: Duration = .milliseconds(200)

    let folder: DataFolder
    let database: AviaryDatabase
    let manager: VMManager
    let driver: BuildDriver
    let golden: GoldenImageBuilder
    let base: BaseImageBuilder
    let output: DaemonOutput
    /// Every VM's network: its gateway and the registered plans (M3 plan task 15).
    let network: BuildNetwork
    /// Writes the gateways' records to the database.
    let sink: RecordSink
    /// Takes the sink's alerts to the run gateways once they exist.
    let alerts: RunAlertRelay

    private init(
        folder: DataFolder, database: AviaryDatabase, manager: VMManager, driver: BuildDriver,
        golden: GoldenImageBuilder, base: BaseImageBuilder, output: DaemonOutput,
        network: BuildNetwork, sink: RecordSink, alerts: RunAlertRelay
    ) {
        self.network = network
        self.sink = sink
        self.alerts = alerts
        self.folder = folder
        self.database = database
        self.manager = manager
        self.driver = driver
        self.golden = golden
        self.base = base
        self.output = output
    }

    /// Opens the database and makes the VM manager and the builders. Starts no VM.
    static func make(_ setup: ForegroundSetup) async throws(AviaryError) -> any ForegroundServices {
        let database: AviaryDatabase
        do {
            database = try AviaryDatabase(folder: setup.folder)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The database could not be opened: \(error)")
        }
        let guest: GuestBinary
        do throws(AviaryError) {
            guest = try GuestBinary.read(
                at: setup.resources.guestBinary, appVersion: DaemonVersion.app)
        } catch {
            try? await database.close()
            throw AviaryError(
                error.code,
                message: "The guest binary \(setup.resources.guestBinary.path) could not be "
                    + "read: \(error.message)")
        }
        let output = setup.output
        let log = setup.log
        // Every VM gets the three gateway helpers from Contents/Helpers, with their sandbox
        // profiles and the model API rules from Contents/Resources.
        // The records of every gateway go to the database; an alert becomes a note of its run.
        let alerts = RunAlertRelay()
        let sink = RecordSink(
            database: database, log: { log.write($0) },
            onAlert: { alerts.forward($0, $1) })
        let network = BuildNetwork(
            helpersFolder: setup.resources.helpers,
            sandboxFolder: setup.resources.sandboxProfiles,
            rulesFolder: setup.resources.gatewayRules,
            owner: GatewayPlans.owner(in: database),
            records: { sink.receive(vm: $0, record: $1) },
            log: { log.write($0) }, report: { output.printError("error: \($0)") })
        let manager = VMManager(
            folder: setup.folder, records: DatabaseVMRecords(database: database),
            driverFactory: VirtualizationDriverFactory(),
            budget: MemoryBudget(fraction: ForegroundPlan.memoryFraction(setup.config)),
            network: network.attacher,
            events: { event in
                if case .waitingForMemory(let requested, let available) = event {
                    output.printError(
                        "Waiting for memory: the build VM needs \(requested) bytes and "
                            + "\(available) are free in the budget.")
                }
            })
        network.stopsVMs(of: manager)
        let driver = BuildDriver(
            folder: setup.folder, database: database, host: VMManagerBuildHost(manager: manager),
            notes: { text in
                log.write(text)
                output.printError("note: \(text)")
            }, gateways: LiveBuildGateways(network: network))
        // The records let the start-up sweep end an image builder a dead daemon left running.
        let tool = HelperImageBuilder(
            resources: setup.resources,
            processRecords: BaseImageBuilder.helperRecordsFolder(in: setup.folder))
        let base = BaseImageBuilder(
            driver: driver, tool: tool, resources: setup.resources, guest: guest,
            helperLog: { line in output.printError("\(line.helper): \(line.text)") })
        return LiveForegroundServices(
            folder: setup.folder, database: database, manager: manager, driver: driver,
            golden: GoldenImageBuilder(driver: driver, guest: guest), base: base, output: output,
            network: network, sink: sink, alerts: alerts)
    }

    /// The gateways of runs over this network, reading secrets from `credentials`. Made once,
    /// where the run coordinator is made; its alerts reach the runs from then on.
    func runGateways(credentials: CredentialStore, links: HostKeychainLinks) -> LiveRunGateways {
        let gateways = LiveRunGateways(
            plans: network.plans, access: .network(network), credentials: credentials,
            records: sink, links: links)
        alerts.set { gateways.alert(run: $0, $1) }
        return gateways
    }

    func recoverVMs() async throws(AviaryError) -> [String] {
        try await manager.recoverAfterRestart().map(\.rawValue)
    }

    func recoverBuilds() async throws(AviaryError) -> [String] {
        try await driver.recoverAfterRestart()
    }

    func sweepStaging() async -> [String] {
        await base.sweepStaging()
    }

    func buildGolden(_ request: GoldenBuildRequest) async throws(AviaryError)
        -> GoldenBuildOutcome
    {
        let line = ImageLine.project(
            projectId: request.projectId, agentId: request.agent.id, guest: .linux)
        return try await following(line) { () async throws(AviaryError) -> GoldenBuildOutcome in
            try await golden.build(request)
        } report: { outcome in
            if case .built(let report) = outcome { return report }
            return nil
        }
    }

    func buildBase(_ request: BaseBuildRequest) async throws(AviaryError) -> BaseBuildOutcome {
        let line = ImageLine.base(
            baseDefinition: request.baseDefinition, agentId: request.agent.id, guest: .linux)
        return try await following(line) { () async throws(AviaryError) -> BaseBuildOutcome in
            try await base.build(request)
        } report: { outcome in
            outcome.report
        }
    }

    func close() async {
        await sink.flush()
        try? await database.close()
    }

    /// Runs `body` while a tail writes the log of the build it starts in `line`.
    private func following<T: Sendable>(
        _ line: ImageLine, _ body: () async throws(AviaryError) -> T,
        report: (T) -> BuildReport?
    ) async throws(AviaryError) -> T {
        let tail = try await BuildLogTail.start(
            line: line, folder: folder, database: database, output: output)
        let pump = Task {
            while !Task.isCancelled {
                await tail.poll()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
        let result: Result<T, AviaryError>
        do throws(AviaryError) {
            result = .success(try await body())
        } catch {
            result = .failure(error)
        }
        pump.cancel()
        await pump.value
        if case .success(let value) = result, let ended = report(value) {
            await tail.finish(ended)
        }
        return try result.get()
    }
}
