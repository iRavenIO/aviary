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

// The foreground build mode of aviaryd.
//
// `aviary image build` asks the running service. These commands do the same work without one:
// `aviaryd image build --project <folder>`. aviaryd loads the configuration, takes the lock of its data
// folder, recovers what a dead daemon left, runs one build and exits.
// Its standard output is the build log as it is written; its standard error carries the
// messages. Its exit status is one of `DaemonExit`. The surface stays
// small: the arguments, the two output streams and the exit status.
//
// The tests in Tests/ (target AviarydTests) reach this file with `@testable import aviaryd`.

// MARK: Exit statuses

/// The exit statuses of aviaryd's foreground mode. The command that started it passes them on unchanged.
enum DaemonExit {
    static let success: Int32 = 0
    /// Wrong usage (64).
    static let usage: Int32 = 64
    /// The image cannot be built (69).
    static let imageNotBuilt: Int32 = 69
    /// An internal error (70).
    static let failure: Int32 = 70
    /// The daemon is unavailable (75): another aviaryd holds the data folder.
    static let unavailable: Int32 = 75
    /// Invalid configuration (78).
    static let configInvalid: Int32 = 78

    /// The status for a build that could not start or run because of `error`.
    // A missing base image, a refused build (free space,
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

/// The versions aviaryd tells.
enum DaemonVersion {
    /// What a person reads: the version of the app.
    static let app = ProductVersion.current
    /// The one in the guest's version. It stays fixed, as APP_VERSION in the Makefile: a new one in
    /// each release would make every base image out of date.
    static let guestStamp = "0.0.0"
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
    /// `aviaryd serve`: the XPC service.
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
    /// The agent `--agent` names when it is left out.
    static let firstVersionAgent = "claude-code"
    /// The agents `--agent` accepts: every bundled definition.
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

/// The lock: one aviaryd per data folder.
///
/// It is an advisory `flock` on `aviaryd.lock` in the data folder. The kernel drops it when the
/// process ends, however it ends, so a dead daemon never leaves a stale lock. The file holds
/// the process id of the holder, for the message of a second aviaryd. Two locks taken in one
/// process also exclude each other, because `flock` belongs to the open file.
final class DataFolderLock: Sendable {
    // The lock file sits at the top of the data folder.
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

/// `logs/aviaryd.log`: 10 MB per file, 5 files.
///
/// Writing is best effort: a log that cannot be written never stops a build.
final class DaemonLog: Sendable {
    static let fileName = "aviaryd.log"
    /// 10 MB per file.
    static let maxFileBytes = 10 * 1000 * 1000
    /// 5 files.
    static let fileCount = 5

    let folder: URL
    private let maxBytes: Int
    private let count: Int
    private let now: @Sendable () -> EpochMicroseconds
    private let state: Mutex<(fd: Int32, size: Int)>

    var url: URL { folder.appendingPathComponent(Self.fileName, isDirectory: false) }

    /// The log in `folder`, normally the data folder's `logs/`.
    // Older files: `aviaryd.log.1` is the newest of them,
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
    /// Marks the VMs a dead daemon left as stopped. Returns their ids.
    func recoverVMs() async throws(AviaryError) -> [String]
    /// Marks the builds a dead daemon left as failed. Returns their ids.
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
    /// The administrator's policy file. Only `live()` names the real path;
    /// a test leaves it nil, so no test reads `/Library/Application Support/Aviary`.
    var systemPolicyPath: String? = nil
    /// The administrator's `managed.yaml` (ADR 0015); named by `live()` only, as above.
    var managedPath: String? = nil
    /// What the configuration is read through; a test says who owns the administrator's file.
    var configFiles: any ConfigFileSystem = LocalConfigFileSystem()
    /// Where the mark of the server policies of a configuration root is kept (ADR 0015). Only
    /// `live()` names the Keychain; a test leaves it nil or gives its own.
    var serverPolicyMarks: (@Sendable (_ configRoot: String) -> any ServerPolicyMarkStore)? = nil

    /// This process's environment.
    static func live() -> DaemonEnvironment {
        DaemonEnvironment(
            homeDirectory: NSHomeDirectory(),
            currentDirectory: FileManager.default.currentDirectoryPath,
            physicalMemory: ProcessInfo.processInfo.physicalMemory,
            appContents: Bundle.main.executableURL.flatMap(appContents(ofExecutable:)),
            output: .live, systemPolicyPath: ConfigRoot.systemPolicyPath,
            managedPath: ServerSettingSource.managedPath,
            serverPolicyMarks: { root in
                KeychainServerPolicyMarkStore(
                    scope: KeychainScope(
                        root: root, realRoot: realConfigRoot(), previewRoot: realPreviewRoot()))
            })
    }

    /// `Contents` of the app, for aviaryd at `Contents/MacOS/aviaryd`.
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
    /// A Project file with no `image` section uses the base image, so `image` is nil.
    static func goldenRequest(
        _ resolved: RunConfigResolver.Resolved, folder: String, agent: AgentDefinition
    ) throws(AviaryError) -> GoldenBuildRequest {
        guard let project = resolved.project, let projectID = project.projectID else {
            throw AviaryError(.notFound, message: "No project is recorded for \(folder).")
        }
        let config = resolved.config
        let root = project.document?.root
        // What is "no image section" in a file that writes `image:` with
        // no keys? Image keys exist only at the Project level, so the Project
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

    /// The memory budget's share of physical memory: `vm.memoryBudgetPercent`.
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
    /// What `serve` needs from outside; tests replace it.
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
        var resolved: RunConfigResolver.Resolved
        do throws(AviaryError) {
            // Only to name the data folder: what may start is judged below, with the server's
            // policy, which lies in that folder.
            resolved = try loadConfiguration(
                options: options, projectFolder: folderPath, starting: false)
        } catch {
            if error.code == .notFound, let folderPath {
                output.printError("error: No project is recorded for \(folderPath).")
                return DaemonExit.usage
            }
            return fail(error)
        }

        // 2. The app's files and the request, before anything on disk changes.
        let resources: BaseImageResources
        var job: Job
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

        // 3. The data folder and its lock.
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

        // The server's policy lies in the data folder: the build meets it too (ADR 0015).
        do {
            let server = serverPolicyStore(options: options, folder: folder)
            do throws(AviaryError) {
                resolved = try loadConfiguration(
                    options: options, projectFolder: folderPath, serverPolicy: server)
                switch job {
                case .golden(let old):
                    if let folderPath {
                        job = .golden(
                            try ForegroundPlan.goldenRequest(
                                resolved, folder: folderPath, agent: old.agent))
                    }
                case .base(let old):
                    job = .base(ForegroundPlan.baseRequest(resolved.config, agent: old.agent))
                }
            } catch {
                return fail(error)
            }
        }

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
            // A cancelled build built no image: 69.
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

    func loadConfiguration(
        options: ForegroundOptions, projectFolder: String?,
        serverPolicy: (any ServerPolicyReading)? = nil, starting: Bool = true
    ) throws(AviaryError) -> RunConfigResolver.Resolved {
        let loader = configLoader(options, serverPolicy: serverPolicy)
        return try RunConfigResolver(loader: loader).resolve(
            loader.load(), projectFolder: projectFolder, starting: starting)
    }

    private func configRoot(_ options: ForegroundOptions) -> ConfigRoot {
        options.configRoot.map { ConfigRoot(path: environment.absolutePath($0)) }
            ?? ConfigRoot(homeDirectory: environment.homeDirectory)
    }

    func serverPolicyStore(options: ForegroundOptions, folder: DataFolder) -> ServerPolicyStore? {
        environment.serverPolicyMarks.map {
            ServerPolicyStore(
                folder: folder.root.path + "/server-policy", marks: $0(configRoot(options).path))
        }
    }

    func configLoader(
        _ options: ForegroundOptions, serverPolicy: (any ServerPolicyReading)? = nil
    ) -> ConfigLoader {
        let root = configRoot(options)
        return ConfigLoader(
            homeDirectory: environment.homeDirectory, root: root,
            fileSystem: environment.configFiles, physicalMemory: environment.physicalMemory,
            clock: { Date() }, systemPolicyPath: environment.systemPolicyPath,
            serverPolicy: serverPolicy, managedPath: environment.managedPath)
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
/// under `images/.building/<build-id>/`, then the rest from the stored log once it ends.
///
/// The build to follow is the newest build of its line that did not exist when the tail
/// started. The lock means no other build of this data folder starts meanwhile.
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
    /// Every VM's network: its gateway and the registered plans.
    let network: BuildNetwork
    /// Writes the gateways' records to the database.
    let sink: RecordSink
    /// Takes the sink's alerts to the run gateways once they exist.
    let alerts: RunAlertRelay
    /// The health of the local log; the person's Resume goes through it.
    let health: LogHealth
    /// The failure path of an event written outside the sink.
    let eventLoss: EventLossReporter
    /// The mark of an own long write.
    let longWrite: LongWriteMark

    private init(
        folder: DataFolder, database: AviaryDatabase, manager: VMManager, driver: BuildDriver,
        golden: GoldenImageBuilder, base: BaseImageBuilder, output: DaemonOutput,
        network: BuildNetwork, sink: RecordSink, alerts: RunAlertRelay,
        health: LogHealth, eventLoss: EventLossReporter, longWrite: LongWriteMark
    ) {
        self.longWrite = longWrite
        self.eventLoss = eventLoss
        self.health = health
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
                at: setup.resources.guestBinary, appVersion: DaemonVersion.guestStamp)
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
        // The log health watches the sink's commits; it is made once the VM manager it
        // pauses exists.
        let logHealth = LogHealthRelay()
        // The one failure path of an event written outside the sink.
        let eventLoss = EventLossReporter(log: { log.write($0) })
        // Own long writes (a run's delete) say so to the log health.
        let longWrite = LongWriteMark()
        let sink = RecordSink(
            database: database, log: { log.write($0) },
            onAlert: { alerts.forward($0, $1) },
            onCommitTime: { logHealth.commitTime($0) },
            onCommitFailure: { logHealth.writeFailed($0) },
            onCommitStalled: { logHealth.commitStalled($0) })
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
                // The log health's timer runs while a VM lives.
                if case .state = event { logHealth.vmChanged() }
                if case .stopped = event { logHealth.vmChanged() }
                if case .waitingForMemory(let requested, let available) = event {
                    output.printError(
                        "Waiting for memory: the build VM needs \(requested) bytes and "
                            + "\(available) are free in the budget.")
                }
            })
        network.stopsVMs(of: manager)
        let health = LogHealth(
            folder: setup.folder,
            pause: { message in
                // The person is told in every case; runs with `failClosed` off are not paused.
                log.write("log: \(message)")
                output.printError("error: \(message)")
                // A pause that failed is tried again, and the person is told which
                // VM keeps running.
                var change = await manager.pauseAll(
                    reason: .log, message: message, sparing: sink.failOpenVMs)
                for _ in 0..<LogPauseRetry.tries where !change.failed.isEmpty {
                    try? await Task.sleep(for: LogPauseRetry.delay)
                    change = await manager.pauseAll(
                        reason: .log, message: message, sparing: sink.failOpenVMs)
                }
                for (vm, why) in change.failed.sorted(by: { $0.key < $1.key }) {
                    let line =
                        "VM \(vm.rawValue) could not be paused for the log and runs on: \(why)"
                    log.write("log: \(line)")
                    output.printError("error: \(line)")
                }
            },
            unpause: { _ = await manager.resumeAll(reason: .log) },
            writeFailureRecord: { reason in
                log.write("The log of Aviary failed: \(reason).")
                try await LogHealth.writeFailureEvents(
                    reason, to: database, at: Date().epochMicroseconds)
            },
            onChange: { sink.setLogState($0) },
            report: { line in
                // A fault the health cannot act on reaches the daemon log and the person.
                log.write("log: \(line)")
                output.printError("error: \(line)")
            },
            testCommit: { try await LogHealth.testWrite(database) },
            writeRecoveryRecord: { stalled in
                log.write(
                    "log: the write returned; the log works again after "
                        + "\(stalled.components.seconds) seconds and the paused VMs go on.")
                try await LogHealth.writeRecoveryEvents(
                    after: stalled, to: database, at: Date().epochMicroseconds)
            })
        logHealth.set(health)
        // The free disk is checked on a timer while a run lives, and a probe write notices
        // a database that hangs while the gateway is idle.
        logHealth.setTimer(
            LogHealthTimer(
                liveRuns: { await manager.runningVMs.count },
                checkDisk: { await health.checkDisk() },
                probe: { try await database.write { _ in } },
                onStall: { health.reportStall($0) },
                onProbeTime: { health.commitTime($0) }))
        longWrite.connect(
            begin: { health.beginLongWrite() }, end: { health.endLongWrite() })
        eventLoss.connect(
            health: { logHealth.writeFailed($0) },
            loss: { sink.noteEventLoss(run: $0, detail: $1) })
        await health.start()
        let driver = BuildDriver(
            folder: setup.folder, database: database, host: VMManagerBuildHost(manager: manager),
            notes: { text in
                log.write(text)
                output.printError("note: \(text)")
            }, gateways: LiveBuildGateways(network: network),
            logFailure: {
                if case .failed(let reason) = health.state { reason } else { nil }
            })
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
            network: network, sink: sink, alerts: alerts, health: health,
            eventLoss: eventLoss, longWrite: longWrite)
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
        await sink.close()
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

/// How often a failed pause for the log is tried again.
enum LogPauseRetry {
    static let tries = 3
    static let delay: Duration = .seconds(2)
}

/// Takes the record sink's commit times and failures to the log health, which is made after the
/// sink. Free space is checked on commits, at most once per `diskCheckInterval`: a log that
/// writes nothing cannot lose a record.
final class LogHealthRelay: Sendable {
    static let diskCheckInterval: Duration = .seconds(5)

    private let health = Mutex<LogHealth?>(nil)
    private let lastDiskCheck = Mutex<ContinuousClock.Instant?>(nil)

    func set(_ health: LogHealth) { self.health.withLock { $0 = health } }

    func commitTime(_ duration: Duration) {
        guard let health = health.withLock({ $0 }) else { return }
        health.commitTime(duration)
        let now = ContinuousClock.now
        let due = lastDiskCheck.withLock { last -> Bool in
            if let last, now - last < Self.diskCheckInterval { return false }
            last = now
            return true
        }
        if due { Task { await health.checkDisk() } }
    }

    private let timer = Mutex<LogHealthTimer?>(nil)

    func setTimer(_ timer: LogHealthTimer) {
        self.timer.withLock { $0 = timer }
        vmChanged()
    }

    /// A VM started or stopped: the timer starts with the first and ends with the last.
    func vmChanged() {
        guard let timer = timer.withLock({ $0 }) else { return }
        Task { await timer.evaluate() }
    }

    func stopTimer() { timer.withLock { $0 }?.stop() }

    /// A commit in flight passed a limit.
    func commitStalled(_ stall: CommitStall) {
        guard let health = health.withLock({ $0 }) else { return }
        health.reportStall(stall)
    }

    func writeFailed(_ reason: String) {
        guard let health = health.withLock({ $0 }) else { return }
        Task { await health.writeFailed(reason) }
    }
}
