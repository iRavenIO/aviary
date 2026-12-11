import ArgumentParser
import AviaryConfig
import AviaryKit
import Foundation

/// `aviary config`: the configuration rows of spec 14.2.
struct ConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Show, validate, edit and locate the configuration files.",
        subcommands: [Show.self, Validate.self, Edit.self, Path.self])
}

/// The option that replaces the configuration root. It exists only in Debug builds (plan task
/// 30); a Release build always reads `~/.aviary`.
struct RootOption: ParsableArguments {
    #if DEBUG
        // Hidden, so the help and the reference (ruling L4) are the same in Debug and Release.
        @Option(
            name: .long,
            help: ArgumentHelp(
                "Use this folder instead of ~/.aviary (Debug builds only). Default: ~/.aviary.",
                valueName: "dir", visibility: .hidden))
        var root: String?
    #endif

    /// The configuration root: the `--root` folder, or `~/.aviary` in the context's home.
    func configRoot(in context: CLIContext) -> ConfigRoot {
        #if DEBUG
            if let root {
                return ConfigRoot(path: context.absolutePath(root))
            }
        #endif
        return ConfigRoot(homeDirectory: context.homeDirectory)
    }
}

/// The `--agent` option. It takes the id of a definition the app bundles (ADR 0006, amendment
/// C59); any other id is refused with the words of the version gate's row for agents without a
/// bundled definition.
enum AgentOption {
    /// The agent used when `--agent` is left out: the catalog's default agent. The name stays
    /// from the first version, which had this one agent.
    static let firstVersionAgent = AgentCatalog.defaultAgent
    /// The ids `--agent` takes: those of the bundled definitions.
    static let bundledAgents = V1Defaults.bundledAgentIDs
    /// The version gate row that refuses agents without a bundled definition.
    static let otherAgentsRule = "agent-enabled"
    /// The version gate row that refuses Agent configuration files.
    static let agentFilesRule = "kind-agent"

    /// Why `config show --agent id` (and `image build` or `image status`) is refused, or `nil`
    /// when it is not.
    // Spec is silent on what --agent changes in the first version. Agent files are not read and
    // level 5 is dropped (ADR 0006, B13), so for a bundled agent the output is the same as
    // without the option.
    static func showRefusal(_ id: String) -> (problem: String, hint: String)? {
        guard !bundledAgents.contains(id) else { return nil }
        return otherAgentRefusal(id)
    }

    /// Why `config edit --agent id` is refused. Every id is: the named file would be an Agent
    /// file, which the first version does not read (plan task 30).
    static func editRefusal(_ id: String) -> (problem: String, hint: String) {
        guard bundledAgents.contains(id) else { return otherAgentRefusal(id) }
        let rule = gateRule(agentFilesRule)
        return (
            "--agent is \(VersionGate.notAvailable) (\(rule?.feature ?? "Agent files"))",
            rule?.instead ?? "use --global"
        )
    }

    private static func otherAgentRefusal(_ id: String) -> (problem: String, hint: String) {
        let value = VersionGate.Scalar.string(id)
        let feature = gateRule(otherAgentsRule)?.feature ?? "other agents"
        return (
            "--agent \(value) is \(VersionGate.notAvailable) (\(feature))",
            "use --agent \(bundledAgents.joined(separator: " or ")), or leave --agent out"
        )
    }

    private static func gateRule(_ id: String) -> VersionGate.Rule? {
        VersionGate.rules.first { $0.id == id }
    }
}

/// The loader and store of one command run, over the real file system at the chosen root.
struct ConfigSession {
    let context: CLIContext
    let loader: ConfigLoader

    init(context: CLIContext, root: ConfigRoot) {
        self.context = context
        self.loader = ConfigLoader(
            homeDirectory: context.homeDirectory, root: root,
            fileSystem: LocalConfigFileSystem(), physicalMemory: context.physicalMemory,
            clock: { Date() })
    }

    var root: ConfigRoot { loader.root }

    /// A store over the same root, for `config edit`.
    func store() -> ConfigStore {
        ConfigStore(
            homeDirectory: context.homeDirectory, root: root,
            fileSystem: LocalConfigStoreFileSystem(), physicalMemory: context.physicalMemory,
            clock: { Date() })
    }

    /// The Project file of the current folder's project, or `nil` when no project records the
    /// folder or one of its parents (spec 13.1).
    func currentProject(in snapshot: ConfigSnapshot) -> LoadedFile? {
        ProjectLookup.find(folder: context.currentDirectory, in: snapshot)
    }

    /// The note printed when the current folder has no project.
    // Spec is silent on `config show`, `edit` and `path` outside a project. The Global file is
    // the one file that applies there, so the commands use it and say so on standard error.
    var noProjectNote: String {
        "No project is recorded for \(shown(context.currentDirectory)); using the Global file."
    }

    /// `path` with the home folder shown as `~`, as spec 13.7 shows paths.
    func shown(_ path: String) -> String {
        Diagnostic.displayPath(path, homeDirectory: context.homeDirectory)
    }

    /// `diagnostics` in the form of spec 13.7, rendered by the loader.
    func render(_ diagnostics: [Diagnostic]) -> String {
        ConfigLoader.render(diagnostics, homeDirectory: context.homeDirectory)
    }

    /// Prints a problem without a file position, with the hint line of spec 13.7.
    func printProblem(_ problem: String, hint: String? = nil) {
        var text = "\(Diagnostic.Severity.error.rawValue): \(problem)"
        if let hint {
            text += "\n" + Diagnostic.hintIndent + "hint: " + hint
        }
        context.printError(text)
    }

    /// Prints an error's message and its diagnostics.
    func printError(_ error: AviaryError) {
        context.printError(error.message)
        if !error.diagnostics.isEmpty {
            context.printError(render(error.diagnostics))
        }
    }
}

extension ConfigCommand {
    /// `aviary config show [--agent <id>] [--effective] [--origins]`.
    struct Show: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the project's file, or the effective configuration for the "
                + "current folder.")

        @Option(
            name: [.customShort("a"), .long],
            help: ArgumentHelp(
                "The agent whose configuration is shown: \(AgentOption.bundledAgents.joined(separator: " or ")). "
                    + "Default: \(AgentOption.firstVersionAgent).",
                valueName: "id"))
        var agent: String?

        @Flag(
            help: ArgumentHelp(
                "Print the effective configuration for the current folder, all levels merged. "
                    + "Default: off, the project's file is printed."))
        var effective = false

        // Spec is silent on --origins without --effective; a file's own keys all come from that
        // file, so --origins shows the effective configuration with each key's origin.
        @Flag(help: "Print the level each key comes from. Implies --effective. Default: off.")
        var origins = false

        @OptionGroup var rootOption: RootOption

        func perform(in context: CLIContext) async -> Int32 {
            let session = ConfigSession(context: context, root: rootOption.configRoot(in: context))
            if let agent, let refusal = AgentOption.showRefusal(agent) {
                session.printProblem(refusal.problem, hint: refusal.hint)
                return ExitStatus.usage
            }
            let snapshot = session.loader.load()
            if effective || origins {
                return showEffective(session, snapshot)
            }
            let project = session.currentProject(in: snapshot)
            if project == nil {
                context.printError(session.noProjectNote)
            }
            return showFile(session, project ?? snapshot.global)
        }

        private func showFile(_ session: ConfigSession, _ file: LoadedFile) -> Int32 {
            let context = session.context
            if file.status == .missing {
                context.printError(
                    "\(session.shown(file.path)) does not exist yet; the built-in defaults apply.")
                return ExitStatus.valid
            }
            if case .contents(let data) = LocalConfigFileSystem().readFileWithoutFollowingLinks(
                atPath: file.path)
            {
                let text = String(decoding: data, as: UTF8.self)
                context.writeOutput(text.hasSuffix("\n") || text.isEmpty ? text : text + "\n")
            }
            guard file.isInvalid else { return ExitStatus.valid }
            context.printError(session.render(file.diagnostics))
            return ExitStatus.invalid
        }

        /// The effective configuration a run started in the current folder would get, or the
        /// refusal it would get (spec 14.2, 13.3).
        // Spec is silent on a folder no project records. A run there starts a new project with
        // no Project file yet, so the Global-only configuration is shown, with a note.
        private func showEffective(_ session: ConfigSession, _ snapshot: ConfigSnapshot) -> Int32 {
            let resolver = RunConfigResolver(loader: session.loader)
            do throws(AviaryError) {
                let resolved: RunConfigResolver.Resolved
                do throws(AviaryError) {
                    resolved = try resolver.resolve(
                        snapshot, projectFolder: session.context.currentDirectory)
                } catch  where error.code == .notFound {
                    session.context.printError(session.noProjectNote)
                    resolved = try resolver.resolve(snapshot, projectFolder: nil)
                }
                if !resolved.output.warnings.isEmpty {
                    session.context.printError(session.render(resolved.output.warnings))
                }
                let lines = try EffectiveListing.lines(
                    resolved.config, withOrigins: origins,
                    homeDirectory: session.context.homeDirectory)
                for line in lines {
                    session.context.print(line)
                }
                return ExitStatus.valid
            } catch {
                session.printError(error)
                return ExitStatus.of(error)
            }
        }
    }

    /// `aviary config validate [<file>]`.
    struct Validate: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Validate a file, or every file under ~/.aviary, and print diagnostics.")

        @Argument(
            help: ArgumentHelp(
                "The file to validate. Default: every configuration file under ~/.aviary.",
                valueName: "file"))
        var file: String?

        @OptionGroup var rootOption: RootOption

        func perform(in context: CLIContext) async -> Int32 {
            let session = ConfigSession(context: context, root: rootOption.configRoot(in: context))
            if let file {
                return validateOne(session, path: context.absolutePath(file))
            }
            return validateAll(session)
        }

        private func validateAll(_ session: ConfigSession) -> Int32 {
            let context = session.context
            let snapshot = session.loader.load()
            let present = snapshot.files.filter { $0.status != .missing }
            if present.isEmpty {
                context.print(
                    "No configuration files in \(session.shown(session.root.path)); the "
                        + "built-in defaults apply.")
                return ExitStatus.valid
            }
            if !snapshot.diagnostics.isEmpty {
                context.print(snapshot.renderedDiagnostics())
            }
            printNotices(present.map { ($0.path, $0.notices) }, session)
            guard snapshot.isValid else { return ExitStatus.invalid }
            context.print(
                "No problems in \(Self.count(present.count)) in "
                    + "\(session.shown(session.root.path)).")
            return ExitStatus.valid
        }

        // Spec is silent on the kind of a file outside the root. A file at the Global or a
        // Project place of the root is read as that kind, like the loader reads it; any other
        // file is read as the kind it declares.
        private func validateOne(_ session: ConfigSession, path: String) -> Int32 {
            let context = session.context
            if LocalConfigFileSystem().itemKind(atPath: path) == .missing {
                // Spec is silent on a file that is not there; it is a wrong argument (usage).
                session.printProblem("\(session.shown(path)) does not exist")
                return ExitStatus.usage
            }
            let snapshot = session.loader.load()
            let kind: ConfigKind?
            if path == session.root.globalFilePath {
                kind = .global
            } else if session.root.projectID(ofFile: path) != nil {
                kind = .project
            } else {
                kind = session.root.deferredKind(ofFile: path)
            }
            let result = session.loader.loadFile(
                atPath: path, expectedKind: kind, neighbours: snapshot.neighbours(ofFile: path))
            if !result.diagnostics.isEmpty {
                context.print(session.render(result.diagnostics))
            }
            printNotices([(path, result.notices)], session)
            guard result.isValid else { return ExitStatus.invalid }
            context.print("No problems in \(session.shown(path)).")
            return ExitStatus.valid
        }

        /// One line for each retired key a file held, under the file's name. A notice does not
        /// change the exit status.
        private func printNotices(
            _ files: [(path: String, notices: [String])], _ session: ConfigSession
        ) {
            for file in files where !file.notices.isEmpty {
                session.context.print("\(session.shown(file.path)):")
                for notice in file.notices { session.context.print("  \(notice)") }
            }
        }

        private static func count(_ files: Int) -> String {
            files == 1 ? "1 file" : "\(files) files"
        }
    }

    /// `aviary config edit [--global | --agent <id>]`.
    struct Edit: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Open the project's (or the named) file in $EDITOR, validating on exit.")

        @Flag(help: "Edit the Global file instead of the project's. Default: off.")
        var global = false

        @Option(
            help: ArgumentHelp(
                "Edit the file of this agent. Not available in this version. Default: none.",
                valueName: "id"))
        var agent: String?

        @OptionGroup var rootOption: RootOption

        func validate() throws {
            if global && agent != nil {
                throw ValidationError("Use --global or --agent, not both.")
            }
        }

        func perform(in context: CLIContext) async -> Int32 {
            let session = ConfigSession(context: context, root: rootOption.configRoot(in: context))
            if let agent {
                let refusal = AgentOption.editRefusal(agent)
                session.printProblem(refusal.problem, hint: refusal.hint)
                return ExitStatus.usage
            }
            let path: String
            if global {
                path = session.root.globalFilePath
            } else if let project = session.currentProject(in: session.loader.load()) {
                path = project.path
            } else {
                context.printError(session.noProjectNote)
                path = session.root.globalFilePath
            }
            return await FileEditor(session: session).edit(path: path)
        }
    }

    /// `aviary config path`.
    struct Path: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the project's configuration file path.")

        @OptionGroup var rootOption: RootOption

        // The path is printed absolute, not with `~`, so `$(aviary config path)` works in a
        // shell.
        func perform(in context: CLIContext) async -> Int32 {
            let session = ConfigSession(context: context, root: rootOption.configRoot(in: context))
            if let project = session.currentProject(in: session.loader.load()) {
                context.print(project.path)
            } else {
                context.printError(session.noProjectNote)
                context.print(session.root.globalFilePath)
            }
            return ExitStatus.valid
        }
    }
}
