import AviaryImages
import Foundation

/// The shells whose startup file the installer edits.
enum ShimShell: String, CaseIterable, Sendable {
    case zsh, bash, fish

    /// The shell a path such as `/bin/zsh` names, or `nil` for an unknown one.
    init?(path: String) {
        self.init(rawValue: (path as NSString).lastPathComponent)
    }

    /// The startup file, relative to the home folder.
    // Bash gets `.bash_profile` (a login shell never reads `.bashrc` alone) and fish gets the
    // end of `config.fish`, not a file of its own in `conf.d`.
    var startupFile: String {
        switch self {
        case .zsh: return ".zshrc"
        case .bash: return ".bash_profile"
        case .fish: return ".config/fish/config.fish"
        }
    }
}

/// What `check()` found for one agent command, such as `claude` or `codex`.
enum ShimStatus: Equatable, Sendable {
    /// `command -v <command>` in a login shell names the shim.
    case installed
    /// Another program of that name comes first; `path` is the one that wins.
    case shadowed(path: String)
    /// A login shell finds no program of that name.
    case missing
}

/// One file the installer would write.
struct ShimChange: Equatable, Sendable {
    /// Absolute path.
    let path: String
    /// The exact lines written. For a startup file these are the lines of the marked block.
    let lines: [String]
    /// True when the file is made executable.
    let executable: Bool
}

enum ShimError: Error, CustomStringConvertible, Equatable {
    case unsafeCommandPath(String)
    case brokenBlock(String)
    case io(String)

    var description: String {
        switch self {
        case .unsafeCommandPath(let path):
            return "The command path cannot be written into a shell script: \(path)"
        case .brokenBlock(let path):
            return "\(path) has a marker of the Aviary block without its partner. Fix it by hand."
        case .io(let text):
            return text
        }
    }
}

/// One agent shim: a file named after the definition's `command` that runs
/// `aviary run -i --agent <id>`.
struct ShimAgent: Equatable, Sendable {
    let id: String
    let command: String

    /// Used only when no definitions folder can be read: the default agent and its command.
    /// Without the definitions the command of another agent is not known.
    static let fallback = [ShimAgent(id: AgentCatalog.defaultAgent, command: "claude")]

    /// The shims of the definitions in `folder`, sorted by id. A definition counts when it
    /// decodes, its id is the file's name and a valid, unreserved agent id, and its command is
    /// a plain file name that no earlier shim and not `aviary` takes. The fallback when none
    /// counts.
    static func load(folder: String?) -> [ShimAgent] {
        var found: [ShimAgent] = []
        if let folder, let names = try? FileManager.default.contentsOfDirectory(atPath: folder) {
            for name in names.sorted() where name.hasSuffix(".json") {
                let id = String(name.dropLast(".json".count))
                guard AgentCatalog.isValid(id), !AgentCatalog.reserved.contains(id),
                    let definition = try? AgentDefinition.load(
                        contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(name)),
                    definition.id == id, isShimName(definition.command),
                    !found.contains(where: { $0.command == definition.command })
                else { continue }
                found.append(ShimAgent(id: id, command: definition.command))
            }
        }
        return found.isEmpty ? fallback : found
    }

    /// A name a shim file may have: `[a-z0-9][a-z0-9._-]*`, at most 64 characters, and not the
    /// `aviary` shim's own name.
    static func isShimName(_ name: String) -> Bool {
        name.count <= 64 && name != "aviary"
            && name.wholeMatch(of: #/[a-z0-9][a-z0-9._-]*/#) != nil
    }
}

/// Installs the command shims and the marked block in a shell startup file. The home folder and the command's path are parameters: no code here
/// reads the real home folder unless the caller passes it.
struct ShimInstaller: Sendable {
    static let openMarker = "# >>> aviary >>>"
    static let closeMarker = "# <<< aviary <<<"

    let home: String
    /// Absolute path of the `aviary` command (`Contents/Helpers/aviary` in the app).
    let command: String
    /// The agent shims, built from the agent definitions.
    let agents: [ShimAgent]

    /// - Parameter agents: the agent shims; by default those of the definitions this process
    ///   ships with.
    init(
        home: String, command: String,
        agents: [ShimAgent] = ShimAgent.load(
            folder: AgentCatalog.liveFolder(environment: ProcessInfo.processInfo.environment))
    ) {
        self.home = home
        self.command = command
        self.agents = agents
    }

    var binFolder: String { home + "/.aviary/bin" }

    /// The shims: one per agent definition, named after its `command` (such as `claude` and
    /// `codex`), which runs that agent, and `aviary`, which runs the command.
    var shims: [(name: String, script: String)] {
        agents.map { agent in
            (
                agent.command,
                "#!/bin/sh\nexec \"\(command)\" run -i --agent \(agent.id) -- \"$@\"\n"
            )
        } + [("aviary", "#!/bin/sh\nexec \"\(command)\" \"$@\"\n")]
    }

    /// The exact changes `install(shell:)` would make, before anything is written.
    func plan(shell: ShimShell) throws -> [ShimChange] {
        try validateCommand()
        var changes = shims.map { shim in
            ShimChange(
                path: binFolder + "/" + shim.name,
                lines: shim.script.split(separator: "\n", omittingEmptySubsequences: false)
                    .dropLast().map(String.init),
                executable: true)
        }
        let file = home + "/" + shell.startupFile
        changes.append(
            ShimChange(path: file, lines: blockLines(shell: shell, file: file), executable: false))
        return changes
    }

    /// Writes the shims and the block. Running it again changes nothing; a block already in the
    /// file is replaced in place.
    func install(shell: ShimShell) throws {
        let changes = try plan(shell: shell)
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: binFolder, withIntermediateDirectories: true)
            for (shim, change) in zip(shims, changes) {
                try write(Data(shim.script.utf8), to: change.path, mode: 0o755)
            }
            let file = home + "/" + shell.startupFile
            let block = (changes.last?.lines ?? []).joined(separator: "\n") + "\n"
            let existing = try read(file)
            let updated: String
            if let existing {
                if let range = try blockRange(in: existing, path: file) {
                    updated = existing.replacingCharacters(in: range, with: block)
                } else if existing.isEmpty {
                    updated = block
                } else {
                    updated = existing + (existing.hasSuffix("\n") ? "\n" : "\n\n") + block
                }
            } else {
                updated = block
            }
            if updated != existing {
                try fm.createDirectory(
                    atPath: (file as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true)
                try writeStartupFile(Data(updated.utf8), to: file)
            }
        } catch let error as ShimError {
            throw error
        } catch {
            throw ShimError.io("Could not write the shims: \(error.localizedDescription)")
        }
    }

    /// Checks the shim of every agent, in the order of `agents`: one login shell per command.
    func checkAll(shellPath: String) -> [(command: String, status: ShimStatus)] {
        agents.map { ($0.command, check(shellPath: shellPath, command: $0.command)) }
    }

    /// Runs `shellPath` as a login shell with `command -v <command>` and compares the answer
    /// with the shim. The shell gets this home folder as `HOME`. A command that is no plain shim
    /// name is never put into the shell's words and counts as missing.
    func check(shellPath: String, command name: String) -> ShimStatus {
        guard ShimAgent.isShimName(name) else { return .missing }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shellPath)
        // `-i` too: zsh reads `.zshrc` only in an interactive shell (`zsh -ic`).
        process.arguments = ["-l", "-i", "-c", "command -v \(name)"]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home
        env.removeValue(forKey: "ZDOTDIR")
        process.environment = env
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return .missing }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        let found = text.split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.last { $0.hasPrefix("/") }
        guard let found else { return .missing }
        return found == binFolder + "/" + name ? .installed : .shadowed(path: found)
    }

    /// Removes the block from the startup files of `shells` and deletes the shims. A startup
    /// file the installer created and that is empty afterwards is deleted too.
    func remove(shells: [ShimShell] = ShimShell.allCases) throws {
        let fm = FileManager.default
        for shell in shells {
            let file = home + "/" + shell.startupFile
            guard let existing = try read(file),
                let range = try blockRange(in: existing, path: file)
            else { continue }
            var text = existing
            text.removeSubrange(range)
            // The install put one blank line before the block; take it back.
            if text.hasSuffix("\n\n") { text.removeLast() }
            if text.isEmpty, (try? fm.destinationOfSymbolicLink(atPath: file)) == nil {
                try? fm.removeItem(atPath: file)
            } else {
                try writeStartupFile(Data(text.utf8), to: file)
            }
        }
        for shim in shims {
            try? fm.removeItem(atPath: binFolder + "/" + shim.name)
        }
        // `rmdir` takes only an empty folder; anything else in it is not ours.
        if rmdir(binFolder) == 0 { rmdir((binFolder as NSString).deletingLastPathComponent) }
    }

    // MARK: - Private

    private func validateCommand() throws {
        let bad = CharacterSet(charactersIn: "\"$`\\\n\r\0")
        if !command.hasPrefix("/") || command.rangeOfCharacter(from: bad) != nil {
            throw ShimError.unsafeCommandPath(command)
        }
    }

    private func blockLines(shell: ShimShell, file: String) -> [String] {
        var lines = [Self.openMarker]
        switch shell {
        case .zsh:
            lines.append("export PATH=\"$HOME/.aviary/bin:$PATH\"")
        case .bash:
            // A login shell reads `.bash_profile` only. When it is absent, the block also
            // sources `.bashrc`, so removing the block restores the absence.
            if !FileManager.default.fileExists(atPath: file) {
                lines.append("[ -f \"$HOME/.bashrc\" ] && . \"$HOME/.bashrc\"")
            }
            lines.append("export PATH=\"$HOME/.aviary/bin:$PATH\"")
        case .fish:
            lines.append("set -gx PATH \"$HOME/.aviary/bin\" $PATH")
        }
        lines.append(Self.closeMarker)
        return lines
    }

    /// The range from the open marker to the end of the close marker's line, or `nil`.
    private func blockRange(in text: String, path: String) throws -> Range<String.Index>? {
        let opens = text.ranges(of: Self.openMarker + "\n")
        let closes = text.ranges(of: Self.closeMarker)
        if opens.isEmpty && closes.isEmpty { return nil }
        guard opens.count == 1, closes.count == 1, opens[0].lowerBound < closes[0].lowerBound,
            opens[0].lowerBound == text.startIndex
                || text[text.index(before: opens[0].lowerBound)] == "\n"
        else { throw ShimError.brokenBlock(path) }
        var end = closes[0].upperBound
        if end < text.endIndex, text[end] == "\n" { end = text.index(after: end) }
        return opens[0].lowerBound..<end
    }

    private func read(_ path: String) throws -> String? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        guard let data = FileManager.default.contents(atPath: path) else {
            throw ShimError.io("Could not read \(path).")
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Keeps the file's mode, and writes to the file a link names, so a link to a folder of
    /// settings stays a link.
    private func writeStartupFile(_ data: Data, to path: String) throws {
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let mode =
            (try? FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int)
            ?? 0o644
        try write(data, to: file, mode: mode)
    }

    private func write(_ data: Data, to path: String, mode: Int) throws {
        let temp = path + ".aviary-tmp"
        guard
            FileManager.default.createFile(
                atPath: temp, contents: data, attributes: [.posixPermissions: mode])
        else { throw ShimError.io("Could not write \(path).") }
        if rename(temp, path) != 0 {
            try? FileManager.default.removeItem(atPath: temp)
            throw ShimError.io("Could not replace \(path).")
        }
    }
}
