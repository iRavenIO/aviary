import Foundation

/// One model of the Model picker's list.
public struct AgentModelEntry: Equatable, Sendable {
    /// The name passed to the agent; it passed the model pattern of amendment C33.
    public let value: String
    /// The label shown in the picker: plain text, at most 80 characters.
    public let label: String
    /// The agent's description of the model: plain text, at most 80 characters, may be empty.
    public let description: String

    public init(value: String, label: String, description: String = "") {
        self.value = value
        self.label = label
        self.description = description
    }
}

/// Where the Model picker's list came from (plan ruling I1).
public enum AgentModelListSource: Equatable, Sendable {
    /// Read from Claude Code on this Mac.
    case claudeCode
    /// The agent definition's own `models` list, with the reason.
    case builtIn(AgentModelListFallback)
}

/// Why the picker shows the definition's own list.
public enum AgentModelListFallback: Equatable, Sendable {
    /// The list has not been asked for yet, or the answer is still coming.
    case asking
    /// No `claude` in any of the fixed places.
    case notInstalled
    /// No answer within the time limit.
    case timedOut
    /// The answer was missing, not JSON, too long, or held no usable model.
    case unreadable
    /// The program ended with a failure before it answered.
    case failed
}

/// The list the picker shows and where it came from.
public struct AgentModelList: Equatable, Sendable {
    public let entries: [AgentModelEntry]
    public let source: AgentModelListSource

    public init(entries: [AgentModelEntry], source: AgentModelListSource) {
        self.entries = entries
        self.source = source
    }
}

/// How the reader starts the program. Tests give a fake, so they never start `claude`.
public struct ModelCatalogLaunch: Equatable, Sendable {
    public let executable: URL
    public let arguments: [String]
    public let environment: [String: String]
    public let workingDirectory: URL
}

/// How a run of the program ended.
public enum ModelCatalogRunEnd: Equatable, Sendable {
    /// The reader had what it needed (or too much) and the program was ended.
    case stoppedByReader
    /// The program ended by itself with this status.
    case exited(Int32)
    /// The time limit passed and the program was ended.
    case timedOut
    /// The program could not be started.
    case couldNotStart
}

/// Starts the program, writes `input` to it, and hands each piece of its standard output to
/// `output` until that returns true, the program ends, or `timeLimit` passes. Before it returns,
/// the program has been ended and reaped.
public protocol ModelCatalogProcessRunner: Sendable {
    func run(
        _ launch: ModelCatalogLaunch, input: Data, timeLimit: Duration,
        output: @escaping @Sendable (Data) -> Bool
    ) async -> ModelCatalogRunEnd
}

/// The Model picker's list from Claude Code on this Mac (plan ruling I1). It asks with the
/// `initialize` control request, which makes no model call, once per start of the app and
/// again on Refresh. Every failure gives the agent definition's own `models` list.
public actor AgentModelCatalog {
    /// The arguments of the call. The request goes to standard input.
    public static let arguments = [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
    ]
    /// The one line written to the program.
    public static let requestLine =
        #"{"type":"control_request","request_id":"r1","request":{"subtype":"initialize"}}"#
        + "\n"
    public static let requestId = "r1"
    /// The most bytes read from the program in all.
    public static let maxOutputBytes = 1 << 20
    /// The most entries kept.
    public static let maxEntries = 64
    /// The longest label or description, in characters.
    public static let maxTextLength = 80
    /// The most Unicode scalars in a label or description.
    public static let maxTextScalars = 160
    public static let defaultTimeLimit: Duration = .seconds(20)
    /// The value Claude Code gives its own default; the picker's Default stands for it.
    public static let defaultValue = "default"

    /// The places the program is looked for, in order. Never a path from a project or from
    /// `PATH`.
    public static func programPlaces(home: URL) -> [URL] {
        [
            home.appendingPathComponent(".local/bin/claude"),
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
            URL(fileURLWithPath: "/usr/local/bin/claude"),
        ]
    }

    /// Variables that would make Claude Code answer for a key, another endpoint or other
    /// code instead of the person's own login. `CLAUDE_CONFIG_DIR` stays: it is where the
    /// person's own login lives.
    public static let droppedVariables: Set<String> = [
        "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_BASE_URL", "NODE_OPTIONS",
    ]

    /// The person's environment without any Aviary variable (the prefix in any case) and
    /// without `droppedVariables`.
    public static func childEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { key, _ in
            !key.uppercased().hasPrefix("AVIARY") && !droppedVariables.contains(key)
        }
    }

    /// Whether a place holds a program this person may run without asking: after links are
    /// resolved, a regular executable file owned by this user or root, and neither it nor its
    /// folder writable by the group or others. So a program another account can change is
    /// never started.
    public static func isTrustedProgram(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        guard FileManager.default.isExecutableFile(atPath: path) else { return false }
        let me = getuid()
        func safe(_ path: String, file: Bool) -> Bool {
            var info = stat()
            guard stat(path, &info) == 0 else { return false }
            let type = info.st_mode & S_IFMT
            guard type == (file ? S_IFREG : S_IFDIR) else { return false }
            return (info.st_uid == me || info.st_uid == 0) && info.st_mode & 0o022 == 0
        }
        return safe(path, file: true)
            && safe((path as NSString).deletingLastPathComponent, file: false)
    }

    /// The definition's own list, which stands in whenever the program gives none.
    public nonisolated let fallbackModels: [String]
    private let runner: any ModelCatalogProcessRunner
    private let home: URL
    private let environment: [String: String]
    private let temporaryRoot: URL
    private let timeLimit: Duration
    private let isExecutable: @Sendable (URL) -> Bool

    private var cached: AgentModelList?
    private var pending: Task<AgentModelList, Never>?

    public init(
        fallbackModels: [String], runner: any ModelCatalogProcessRunner, home: URL,
        environment: [String: String], temporaryRoot: URL,
        timeLimit: Duration = AgentModelCatalog.defaultTimeLimit,
        isExecutable: @escaping @Sendable (URL) -> Bool = AgentModelCatalog.isTrustedProgram
    ) {
        self.fallbackModels = fallbackModels
        self.runner = runner
        self.home = home
        self.environment = environment
        self.temporaryRoot = temporaryRoot
        self.timeLimit = timeLimit
        self.isExecutable = isExecutable
    }

    /// The list. The first call asks the program; later calls give the same answer until
    /// `refresh` is true. Calls that come while it asks share that one call.
    public func list(refresh: Bool = false) async -> AgentModelList {
        if !refresh, let cached { return cached }
        if let pending { return await pending.value }
        let task = Task { await self.ask() }
        pending = task
        let result = await task.value
        cached = result
        pending = nil
        return result
    }

    /// The list for this fallback reason.
    public nonisolated func fallback(_ reason: AgentModelListFallback) -> AgentModelList {
        AgentModelList(
            entries: fallbackModels.map {
                AgentModelEntry(value: $0, label: SessionSettingsText.modelLabel($0))
            },
            source: .builtIn(reason))
    }

    private func ask() async -> AgentModelList {
        guard let program = Self.programPlaces(home: home).first(where: isExecutable) else {
            return fallback(.notInstalled)
        }
        let folder = temporaryRoot.appendingPathComponent(
            "aviary-model-list-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        } catch {
            return fallback(.failed)
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let launch = ModelCatalogLaunch(
            executable: program, arguments: Self.arguments,
            environment: Self.childEnvironment(environment), workingDirectory: folder)
        let scanner = ControlResponseScanner(maxBytes: Self.maxOutputBytes)
        let end = await runner.run(
            launch, input: Data(Self.requestLine.utf8), timeLimit: timeLimit,
            output: { scanner.feed($0) })
        if let answer = scanner.finish() {
            if let entries = Self.entries(fromAnswer: answer) {
                return AgentModelList(entries: entries, source: .claudeCode)
            }
            return fallback(.unreadable)
        }
        switch end {
        case .timedOut: return fallback(.timedOut)
        case .couldNotStart: return fallback(.failed)
        case .exited(let status) where status != 0: return fallback(.failed)
        case .exited, .stoppedByReader: return fallback(.unreadable)
        }
    }

    // MARK: Reading the answer

    private struct Answer: Decodable {
        let type: String?
        let response: Outer?
        struct Outer: Decodable {
            let subtype: String?
            let requestId: String?
            let response: Inner?
            enum CodingKeys: String, CodingKey {
                case subtype, response
                case requestId = "request_id"
            }
        }
        /// Only `models` is declared, so nothing else of the answer (such as `account`) is
        /// kept.
        struct Inner: Decodable {
            let models: [Model]?
        }
        struct Model: Decodable {
            let value: String?
            let displayName: String?
            let description: String?
            enum CodingKeys: String, CodingKey { case value, displayName, description }
            /// A model of the wrong shape becomes an empty one, which the check drops, so it
            /// does not cost the other models.
            init(from decoder: any Decoder) throws {
                let box = try? decoder.container(keyedBy: CodingKeys.self)
                value = try? box?.decodeIfPresent(String.self, forKey: .value)
                displayName = try? box?.decodeIfPresent(String.self, forKey: .displayName)
                description = try? box?.decodeIfPresent(String.self, forKey: .description)
            }
        }
    }

    /// Whether a line is the answer to the request: a JSON object with `type` equal to
    /// `control_response` whose request id, when given, is ours.
    static func isAnswer(_ line: Data) -> Bool {
        guard let answer = try? JSONDecoder().decode(Answer.self, from: line),
            answer.type == "control_response"
        else { return false }
        let id = answer.response?.requestId
        return id == nil || id == requestId
    }

    /// The entries of an answer line, or nil when it holds no usable model. `default` is left
    /// out (the picker's Default stands for it); every other value must pass the pattern of
    /// amendment C33 exactly; the first of equal values counts; at most `maxEntries`.
    static func entries(fromAnswer line: Data) -> [AgentModelEntry]? {
        guard let answer = try? JSONDecoder().decode(Answer.self, from: line),
            let outer = answer.response, outer.subtype == nil || outer.subtype == "success",
            let models = outer.response?.models
        else { return nil }
        var out: [AgentModelEntry] = []
        var seen: Set<String> = []
        var sawDefault = false
        for model in models {
            guard let value = model.value else { continue }
            if value == defaultValue {
                sawDefault = true
                continue
            }
            guard SessionSettingsText.isModelName(value), !seen.contains(value) else { continue }
            seen.insert(value)
            let label = plainText(model.displayName ?? "")
            out.append(
                AgentModelEntry(
                    value: value,
                    label: label.isEmpty ? SessionSettingsText.modelLabel(value) : label,
                    description: plainText(model.description ?? "")))
            if out.count == maxEntries { break }
        }
        return out.isEmpty && !sawDefault ? nil : out
    }

    /// Untrusted text as plain text: control, format (such as a right-to-left override),
    /// separator, private and unassigned characters removed, spaces at the ends dropped, then
    /// cut to `maxTextLength` characters.
    static func plainText(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse,
                .surrogate, .unassigned:
                continue
            default:
                scalars.append(scalar)
            }
        }
        let clean = String(scalars).trimmingCharacters(in: .whitespaces)
        // A character may hold any number of combining marks, so the scalars are cut too.
        var cut = String.UnicodeScalarView()
        for scalar in String(clean.prefix(maxTextLength)).unicodeScalars.prefix(maxTextScalars) {
            cut.append(scalar)
        }
        return String(cut)
    }
}

/// Reads the program's output line by line until the answer line, within a byte bound. Lines
/// before it (hook lines) are skipped; only a line that starts with `{` is decoded. Past the
/// bound it stops and gives no answer.
final class ControlResponseScanner: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var total = 0
    private var buffer = Data()
    private var answer: Data?
    private var done = false
    private var decodedLines = 0

    init(maxBytes: Int) { self.maxBytes = maxBytes }

    /// How many lines were decoded as JSON.
    var decoded: Int { lock.withLock { decodedLines } }

    /// Takes one piece of output; true when the reader needs no more.
    func feed(_ chunk: Data) -> Bool {
        lock.withLock {
            if done { return true }
            total += chunk.count
            if total > maxBytes {
                buffer = Data()
                done = true
                return true
            }
            buffer.append(chunk)
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: 0x0A) {
                if look(at: buffer[start..<newline]) {
                    buffer = Data()
                    done = true
                    return true
                }
                start = buffer.index(after: newline)
            }
            // The buffer is cut once per piece.
            if start != buffer.startIndex { buffer = Data(buffer[start...]) }
            return false
        }
    }

    /// The answer line, after a last line with no line end is looked at.
    func finish() -> Data? {
        lock.withLock {
            if !done, !buffer.isEmpty { _ = look(at: buffer[...]) }
            done = true
            buffer = Data()
            return answer
        }
    }

    /// Whether the line is the answer; keeps it when it is. Called under the lock.
    private func look(at line: Data.SubSequence) -> Bool {
        guard let first = line.first(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }),
            first == UInt8(ascii: "{")
        else { return false }
        decodedLines += 1
        let data = Data(line)
        guard AgentModelCatalog.isAnswer(data) else { return false }
        answer = data
        return true
    }
}

/// Runs the program with `posix_spawn` in a process group of its own, so hooks and servers it
/// starts can be ended with it. Standard error goes to `/dev/null`; no other descriptor is
/// passed on. The output is read until the reader has enough, the program ends, or the time
/// limit passes, whichever is first; the end of the pipe is never waited for, since a
/// grandchild may hold it open. At the end the whole group gets SIGTERM and, after
/// `killGrace`, SIGKILL, and the program is reaped before the call returns. A grandchild that
/// leaves the group by itself (`setsid`) is out of reach.
public struct SystemModelCatalogRunner: ModelCatalogProcessRunner {
    public let killGrace: Duration

    public init(killGrace: Duration = .seconds(2)) { self.killGrace = killGrace }

    public func run(
        _ launch: ModelCatalogLaunch, input: Data, timeLimit: Duration,
        output: @escaping @Sendable (Data) -> Bool
    ) async -> ModelCatalogRunEnd {
        let grace = killGrace
        return await withCheckedContinuation { continuation in
            let thread = Thread {
                continuation.resume(
                    returning: Self.runBlocking(
                        launch, input: input, timeLimit: timeLimit, grace: grace,
                        output: output))
            }
            thread.name = "Aviary model list reader"
            thread.start()
        }
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000
    }

    private static func now() -> Int64 {
        Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000)
    }

    /// The whole run, on a thread of its own.
    static func runBlocking(
        _ launch: ModelCatalogLaunch, input: Data, timeLimit: Duration, grace: Duration,
        output: (Data) -> Bool
    ) -> ModelCatalogRunEnd {
        var inFds: [Int32] = [-1, -1]
        var outFds: [Int32] = [-1, -1]
        guard pipe(&inFds) == 0 else { return .couldNotStart }
        guard pipe(&outFds) == 0 else {
            close(inFds[0])
            close(inFds[1])
            return .couldNotStart
        }
        let writeEnd = inFds[1]
        let readEnd = outFds[0]
        defer {
            close(writeEnd)
            close(readEnd)
        }
        let pid: pid_t
        do {
            defer {
                close(inFds[0])
                close(outFds[1])
            }
            guard let spawned = spawn(launch, stdin: inFds[0], stdout: outFds[1]) else {
                return .couldNotStart
            }
            pid = spawned
        }
        _ = fcntl(writeEnd, F_SETNOSIGPIPE, 1)
        _ = fcntl(writeEnd, F_SETFL, fcntl(writeEnd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(readEnd, F_SETFL, fcntl(readEnd, F_GETFL) | O_NONBLOCK)
        input.withUnsafeBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 { _ = write(writeEnd, base, raw.count) }
        }

        let deadline = now() + milliseconds(timeLimit)
        var decision: ModelCatalogRunEnd?
        var outputEnded = false
        var chunk = [UInt8](repeating: 0, count: 65_536)

        /// Reads what is there now; true when the reader needs no more.
        func drain() -> Bool {
            while true {
                let count = read(readEnd, &chunk, chunk.count)
                if count > 0 {
                    if output(Data(chunk[0..<count])) { return true }
                } else {
                    if count == 0 { outputEnded = true }
                    return false
                }
            }
        }

        while decision == nil {
            if hasExited(pid) {
                // The program ended: take what it wrote, but never wait for the pipe's end,
                // which a grandchild may hold open.
                if drain() { decision = .stoppedByReader }
                break
            }
            let left = deadline - now()
            if left <= 0 {
                decision = .timedOut
                break
            }
            if outputEnded {
                // Nothing more can come; wait for the program to end, up to the limit.
                usleep(UInt32(min(left, 20)) * 1000)
                continue
            }
            var fds = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
            _ = poll(&fds, 1, Int32(min(left, 50)))
            if drain() { decision = .stoppedByReader }
        }

        // End the whole group while the program is not reaped yet, so its id cannot be
        // taken by another process meanwhile.
        kill(-pid, SIGTERM)
        let graceEnd = now() + milliseconds(grace)
        while !hasExited(pid), now() < graceEnd { usleep(10_000) }
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        if let decision { return decision }
        // Exit status as the shell gives it: the code, or 128 and the signal.
        let signal = status & 0x7f
        return .exited(signal == 0 ? (status >> 8) & 0xff : 128 + signal)
    }

    /// Whether the program has ended, without reaping it.
    private static func hasExited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        return result == 0 && info.si_pid == pid
    }

    /// Starts the program in a process group of its own, with only the three standard
    /// descriptors, default signal handling and no blocked signal.
    private static func spawn(_ launch: ModelCatalogLaunch, stdin: Int32, stdout: Int32)
        -> pid_t?
    {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_adddup2(&actions, stdin, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addchdir_np(&actions, launch.workingDirectory.path)
        var defaults = sigset_t()
        sigfillset(&defaults)
        var empty = sigset_t()
        sigemptyset(&empty)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &empty)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(
            &attributes,
            Int16(
                POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF
                    | POSIX_SPAWN_SETSIGMASK))
        let argv = ([launch.executable.path] + launch.arguments).map { strdup($0) } + [nil]
        let envp = launch.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv + envp { free(pointer) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(
            &pid, launch.executable.path, &actions, &attributes, argv, envp)
        return result == 0 ? pid : nil
    }
}

extension AgentModelCatalog {
    /// The app's catalog: present when a built-in agent definition in the app's bundle names
    /// the `claude-code-initialize` reader. Never present inside a test run, so no test starts
    /// the real `claude`.
    public static let shared: AgentModelCatalog? = {
        let environment = ProcessInfo.processInfo.environment
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil || NSClassFromString("XCTestCase") != nil
        {
            return nil
        }
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("agents"),
            let fallback = readerFallback(definitionsIn: folder)
        else { return nil }
        return AgentModelCatalog(
            fallbackModels: fallback, runner: SystemModelCatalogRunner(),
            home: FileManager.default.homeDirectoryForCurrentUser, environment: environment,
            temporaryRoot: FileManager.default.temporaryDirectory)
    }()

    /// The `launch.models` of the first definition in `folder` whose `launch.modelList` is
    /// `claude-code-initialize`; nil when none names it.
    public static func readerFallback(definitionsIn folder: URL) -> [String]? {
        let files =
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                let fallback = readerFallback(definition: data)
            else { continue }
            return fallback
        }
        return nil
    }

    /// The `launch.models` of one definition when it names the reader.
    public static func readerFallback(definition data: Data) -> [String]? {
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let launch = top["launch"] as? [String: Any],
            launch["modelList"] as? String == "claude-code-initialize"
        else { return nil }
        let models = (launch["models"] as? [Any])?.compactMap { $0 as? String } ?? []
        return models.filter(SessionSettingsText.isModelName)
    }
}
