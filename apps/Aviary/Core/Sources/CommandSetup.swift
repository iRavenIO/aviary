import Foundation

/// Setup step 2 (B2): puts the `aviary` command in the terminal. It runs the app's own
/// `aviary shims install` (`cli/aviary/Shims`), which writes the shims to `~/.aviary/bin` and the
/// block between `# >>> aviary >>>` and `# <<< aviary <<<` in the shell's startup file. Nothing
/// here writes a file itself, and the home folder and the program runner come in through the
/// initialiser, so tests use a temporary folder and a fake runner.
public struct CommandSetup: Sendable {
    /// What a run of the command gave back.
    public struct Output: Sendable, Equatable {
        public var status: Int32
        public var output: String
        public var error: String
        public init(status: Int32, output: String, error: String = "") {
            self.status = status
            self.output = output
            self.error = error
        }
    }

    /// Runs `program` with `arguments` and returns its exit status and output.
    public typealias Runner = @Sendable (_ program: URL, _ arguments: [String]) async -> Output

    /// One file the installer would write, as its plan prints it.
    public struct Change: Sendable, Equatable {
        public var path: String
        public var lines: [String]
        public init(path: String, lines: [String]) {
            self.path = path
            self.lines = lines
        }
    }

    /// The marker that opens the installer's block (`ShimInstaller.openMarker`).
    public static let openMarker = "# >>> aviary >>>"

    /// The command that runs the installer: the wrapper, which sets the app's roots.
    public let program: URL
    public let home: URL
    /// zsh, bash or fish.
    public let shell: String
    private let runner: Runner

    public init(program: URL, home: URL, shell: String, runner: @escaping Runner) {
        self.program = program
        self.home = home
        self.shell = shell
        self.runner = runner
    }

    /// The shell `$SHELL` names when the installer knows it, else zsh (the macOS default).
    public static func shell(environment: [String: String]) -> String {
        let name = ((environment["SHELL"] ?? "") as NSString).lastPathComponent
        return ["zsh", "bash", "fish"].contains(name) ? name : "zsh"
    }

    /// The startup file the installer edits for `shell`, relative to the home folder. The same
    /// table as `ShimShell.startupFile` (amendment B8).
    public static func startupFile(shell: String) -> String {
        switch shell {
        case "bash": ".bash_profile"
        case "fish": ".config/fish/config.fish"
        default: ".zshrc"
        }
    }

    /// The startup file, with `~` for the home folder.
    public var startupFileShown: String { "~/" + Self.startupFile(shell: shell) }

    /// The folder of the shims.
    /// The preview uses `~/.aviary/bin` on purpose: `ShimInstaller` fixes it (spec 12.8, B8),
    /// and the preview's own `bin/aviary` is the wrapper the shims run; a shim would replace it.
    public var binFolder: URL { home.appendingPathComponent(".aviary/bin", isDirectory: true) }

    private var arguments: [String] {
        ["shims", "install", "--shell", shell, "--command", program.path]
    }

    /// Whether the `aviary` shim exists and the startup file holds the block.
    public func isInstalled() -> Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: binFolder.appendingPathComponent("aviary").path)
        else { return false }
        let file = home.appendingPathComponent(Self.startupFile(shell: shell))
        guard let data = fm.contents(atPath: file.path) else { return false }
        return String(decoding: data, as: UTF8.self).contains(Self.openMarker)
    }

    /// The installer's plan, without writing anything.
    public func plan() async throws(CommandSetupError) -> [Change] {
        let result = await runner(program, arguments)
        guard result.status == 0 else { throw .failed(Self.reason(result)) }
        return Self.parse(result.output)
    }

    /// Writes the shims and the block.
    public func install() async throws(CommandSetupError) {
        let result = await runner(program, arguments + ["--yes"])
        guard result.status == 0 else { throw .failed(Self.reason(result)) }
    }

    /// The changes in the installer's output: a line `Would write <path>:` (or `Write`) and the
    /// lines under it, each indented by four spaces.
    public static func parse(_ output: String) -> [Change] {
        var changes: [Change] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(line)
            if text.hasPrefix("    "), !changes.isEmpty {
                changes[changes.count - 1].lines.append(String(text.dropFirst(4)))
                continue
            }
            for prefix in ["Would write ", "Write "] where text.hasPrefix(prefix) {
                guard text.hasSuffix(":") else { continue }
                let path = String(text.dropFirst(prefix.count).dropLast())
                changes.append(Change(path: path, lines: []))
            }
        }
        return changes
    }

    /// The first line of the error output, else of the output, else the exit status.
    static func reason(_ result: Output) -> String {
        let pick = { (text: String) in
            text.split(separator: "\n").first.map {
                $0.trimmingCharacters(in: .whitespaces)
            }
        }
        if let line = pick(result.error), !line.isEmpty { return line }
        if let line = pick(result.output), !line.isEmpty { return line }
        return "The aviary command ended with status \(result.status)."
    }

    /// Runs a program with no input and reads its output. Used by the app, not by tests.
    public static let liveRunner: Runner = { program, arguments in
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = program
                process.arguments = arguments
                let out = Pipe()
                let err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    continuation.resume(
                        returning: Output(
                            status: -1, output: "",
                            error: "Could not start \(program.path): \(error.localizedDescription)"
                        ))
                    return
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                let errData = err.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(
                    returning: Output(
                        status: process.terminationStatus,
                        output: String(decoding: outData, as: UTF8.self),
                        error: String(decoding: errData, as: UTF8.self)))
            }
        }
    }
}

/// Why the command step failed.
public enum CommandSetupError: Error, Sendable, Equatable {
    case failed(String)

    public var sentence: String {
        switch self {
        case .failed(let text): text
        }
    }
}
