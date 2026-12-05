import ArgumentParser
import Darwin
import Foundation

extension ShimShell: ExpressibleByArgument {}

/// `aviary completion <zsh|bash|fish>` and `aviary completion install [--shell <s>]` (premium
/// plan D2, ruling G4). The scripts come from swift-argument-parser.
struct CompletionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "completion",
        abstract: "Print or install the shell completion script for zsh, bash or fish.",
        discussion: """
            aviary completion zsh prints the script. aviary completion install writes it to \
            the completion folder of Aviary's own folder and prints the one line to add to \
            your shell's startup file. It never changes a startup file.
            """,
        subcommands: [Show.self, Install.self],
        defaultSubcommand: Show.self)

    /// The script for `shell`.
    static func script(for shell: ShimShell) -> String {
        switch shell {
        case .zsh: return AviaryCommand.completionScript(for: .zsh)
        case .bash: return AviaryCommand.completionScript(for: .bash)
        case .fish: return AviaryCommand.completionScript(for: .fish)
        }
    }

    struct Show: ContextCommand {
        static let configuration = CommandConfiguration(
            commandName: "show", abstract: "Print the completion script of a shell.")

        @Argument(help: ArgumentHelp("The shell: zsh, bash or fish.", valueName: "shell"))
        var shell: ShimShell

        func perform(in context: CLIContext) async -> Int32 {
            context.writeOutput(CompletionCommand.script(for: shell))
            return ExitStatus.valid
        }
    }

    struct Install: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Write the completion script and print the line for the startup file.")

        @Option(
            name: .long,
            help: ArgumentHelp(
                "The shell: zsh, bash or fish. Default: the one $SHELL names.",
                valueName: "shell"))
        var shell: String?

        func perform(in context: CLIContext) async -> Int32 {
            guard let target = ShimsCommand.resolveShell(shell, context: context) else {
                context.printError("Unknown shell. Use --shell zsh, bash or fish.")
                return ExitStatus.usage
            }
            let installer = CompletionInstaller(root: CompletionInstaller.root(context: context))
            do {
                let path = try installer.install(
                    shell: target, script: CompletionCommand.script(for: target))
                context.print("Wrote " + path + ".")
                context.print(
                    "To turn completion on, add this line to ~/" + target.startupFile + ":")
                context.print("    " + CompletionInstaller.startupLine(shell: target, path: path))
                context.print("Then open a new terminal window.")
                return ExitStatus.valid
            } catch {
                context.printError("aviary: \(error)")
                return ExitStatus.failure
            }
        }
    }
}

/// Writes a completion script into `<root>/completion` and nowhere else.
struct CompletionInstaller: Sendable {
    /// Aviary's own folder: `AVIARY_ROOT`, which the preview's wrapper sets, else `~/.aviary`.
    let root: String

    // Spec is silent on where the script goes. The folder the wrapper lives in (`<root>/bin`)
    // has a sibling `completion`, so nothing outside Aviary's own folder is written.
    static func root(context: CLIContext) -> String {
        if let named = context.environment["AVIARY_ROOT"], !named.isEmpty {
            return DaemonLauncher.absolutePath(
                named, home: context.homeDirectory, current: context.currentDirectory)
        }
        return context.homeDirectory + "/.aviary"
    }

    /// The file name of each shell's script.
    static func fileName(_ shell: ShimShell) -> String { "aviary." + shell.rawValue }

    /// The line the person adds to the shell's startup file.
    static func startupLine(shell: ShimShell, path: String) -> String {
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        switch shell {
        case .zsh: return "autoload -Uz compinit && compinit && source " + quoted
        case .bash, .fish: return "source " + quoted
        }
    }

    /// Writes `script` for `shell` and returns the file's path. A link at the folder or the
    /// file is refused: it could point outside Aviary's own folder.
    func install(shell: ShimShell, script: String) throws -> String {
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                atPath: root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw ShimError.io("Could not make \(root).")
        }
        let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let folder = realRoot + "/completion"
        switch kind(folder) {
        case .missing:
            guard mkdir(folder, 0o755) == 0 else {
                throw ShimError.io("Could not make \(folder).")
            }
        case .folder: break
        case .link: throw ShimError.io("\(folder) is a link. It is left alone.")
        case .file, .other:
            throw ShimError.io("\(folder) is not a folder. It is left alone.")
        }
        let file = folder + "/" + Self.fileName(shell)
        switch kind(file) {
        case .missing, .file: break
        case .link: throw ShimError.io("\(file) is a link. It is left alone.")
        case .folder, .other: throw ShimError.io("\(file) is not a file. It is left alone.")
        }
        try write(Data(script.utf8), to: file, in: folder)
        return file
    }

    private enum Kind { case missing, file, folder, link, other }

    /// What is at `path`, without following a link.
    private func kind(_ path: String) -> Kind {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return .link
        case S_IFDIR: return .folder
        case S_IFREG: return .file
        default: return .other
        }
    }

    /// Writes a new file next to `path` and renames it over `path`. The new file is opened
    /// with `O_EXCL | O_NOFOLLOW`, so a link put there in the meantime is not followed.
    private func write(_ data: Data, to path: String, in folder: String) throws {
        let temp = folder + "/.aviary-completion-\(getpid())-\(UUID().uuidString)"
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw ShimError.io("Could not write \(path).") }
        let written = data.withUnsafeBytes { bytes in
            Darwin.write(fd, bytes.baseAddress, bytes.count)
        }
        close(fd)
        guard written == data.count, rename(temp, path) == 0 else {
            unlink(temp)
            throw ShimError.io("Could not write \(path).")
        }
    }
}
