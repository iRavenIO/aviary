import ArgumentParser
import AviaryConfig
import AviaryKit
import Foundation

/// `aviary config`: the configuration rows.
struct ConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Show, validate, edit and locate the configuration files.",
        subcommands: [
            Show.self, Validate.self, Edit.self, Path.self, Policy.self, Server.self, Keys.self,
        ])
}

/// The option that replaces the configuration root. It exists only in Debug builds; a Release build always reads `~/.aviary`.
struct RootOption: ParsableArguments {
    #if DEBUG
        // Hidden, so the help and the reference are the same in Debug and Release.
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

/// The `--agent` option. It takes the id of a definition the app bundles; any other id is refused with the words of the version gate's row for agents without a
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
    // level 5 is dropped, so for a bundled agent the output is the same as
    // without the option.
    static func showRefusal(_ id: String) -> (problem: String, hint: String)? {
        guard !bundledAgents.contains(id) else { return nil }
        return otherAgentRefusal(id)
    }

    /// Why `config edit --agent id` is refused. Every id is: the named file would be an Agent
    /// file, which the first version does not read.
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
            clock: { Date() }, systemPolicyPath: Self.systemPolicyPath(in: context))
    }

    /// The administrator's policy place: the real one. A Debug build lets a test move it with
    /// `AVIARY_SYSTEM_POLICY` (an empty value reads none), so no test reads `/Library`.
    static func systemPolicyPath(in context: CLIContext) -> String? {
        #if DEBUG
            if let moved = context.environment["AVIARY_SYSTEM_POLICY"] {
                return moved.isEmpty ? nil : moved
            }
        #endif
        return ConfigRoot.systemPolicyPath
    }

    var root: ConfigRoot { loader.root }

    /// The administrator's `managed.yaml`: the real place. A Debug build lets a test move it
    /// with `AVIARY_MANAGED` (an empty value reads none). The loader above does not get it: this
    /// command starts nothing.
    static func managedPath(in context: CLIContext) -> String? {
        #if DEBUG
            if let moved = context.environment["AVIARY_MANAGED"] {
                return moved.isEmpty ? nil : moved
            }
        #endif
        return ServerSettingSource.managedPath
    }

    /// A store over the same root, for `config edit`.
    func store() -> ConfigStore {
        ConfigStore(
            homeDirectory: context.homeDirectory, root: root,
            fileSystem: LocalConfigStoreFileSystem(), physicalMemory: context.physicalMemory,
            clock: { Date() })
    }

    /// The Project file of the current folder's project, or `nil` when no project records the
    /// folder or one of its parents.
    func currentProject(in snapshot: ConfigSnapshot) -> LoadedFile? {
        ProjectLookup.find(folder: context.currentDirectory, in: snapshot)
    }

    /// The note printed when the current folder has no project.
    // Spec is silent on `config show`, `edit` and `path` outside a project. The Global file is
    // the one file that applies there, so the commands use it and say so on standard error.
    var noProjectNote: String {
        "No project is recorded for \(shown(context.currentDirectory)); using the Global file."
    }

    /// `path` with the home folder shown as `~`, shows paths.
    func shown(_ path: String) -> String {
        Diagnostic.displayPath(path, homeDirectory: context.homeDirectory)
    }

    /// `diagnostics` in the form, rendered by the loader.
    func render(_ diagnostics: [Diagnostic]) -> String {
        ConfigLoader.render(diagnostics, homeDirectory: context.homeDirectory)
    }

    /// Prints a problem without a file position, with the hint line.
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
        /// refusal it would get.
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
            abstract: "Validate a file, or every file under ~/.aviary, and print diagnostics. "
                + "A Policy file is checked as a policy.")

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
            if Self.declaresPolicy(path: path, root: session.root) {
                return validatePolicy(session, path: path)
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

        /// True for the person's policy place and for any file that says `kind: Policy`.
        private static func declaresPolicy(path: String, root: ConfigRoot) -> Bool {
            if path == root.policyFilePath { return true }
            guard
                case .contents(let data) = LocalConfigFileSystem()
                    .readFileWithoutFollowingLinks(atPath: path),
                case .document(let document) = YAMLPass.run(
                    data, fileURL: URL(fileURLWithPath: path))
            else { return false }
            return document.root["kind"]?.string == "Policy"
        }

        /// The schema and meaning checks of a Policy file, as the loader makes them.
        private func validatePolicy(_ session: ConfigSession, path: String) -> Int32 {
            let state = PolicySource(
                systemPath: nil, personPath: path, fileSystem: LocalConfigFileSystem()
            ).load()
            if case .invalid(_, let diagnostics, _) = state {
                session.context.print(session.render(diagnostics))
                return ExitStatus.invalid
            }
            guard state.notices.isEmpty else {
                session.context.print(session.render(state.notices))
                session.context.print("\(session.shown(path)) is valid, with warnings.")
                return ExitStatus.valid
            }
            session.context.print("No problems in \(session.shown(path)).")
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

    /// `aviary config server`.
    struct Server: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show the server in force and where its address comes from.")

        @OptionGroup var rootOption: RootOption

        func perform(in context: CLIContext) async -> Int32 {
            let root = rootOption.configRoot(in: context)
            var ask: (@Sendable () async -> Policy.DaemonAnswer)?
            if Policy.daemonServes(root, context: context) {
                ask = { await Policy.askDaemon(context: context) }
            }
            return await perform(in: context, daemon: ask)
        }

        func perform(
            in context: CLIContext, daemon: (@Sendable () async -> Policy.DaemonAnswer)?
        ) async -> Int32 {
            let session = ConfigSession(context: context, root: rootOption.configRoot(in: context))
            let setting = ServerSettingSource(
                managedPath: ConfigSession.managedPath(in: context),
                fileSystem: session.loader.fileSystem
            ).setting(global: session.loader.load().global)
            func clean(_ text: String) -> String { SafeText.clean(text, keepNewlines: false) }
            if let problem = setting.problem {
                context.printError(
                    "The administrator's file is not valid, so nothing new starts: "
                        + clean(problem))
                return ExitStatus.invalid
            }
            let source =
                switch setting.source {
                case .managed: "the administrator's file, managed.yaml"
                case .person: "your settings"
                case .standard: "the default"
                }
            context.print("Server: " + clean(setting.address ?? "cannot be told"))
            context.print("Source: " + source)
            context.print("Client id: " + clean(setting.clientId ?? "none"))
            context.print("Sign-in required: " + (setting.signInRequired ? "yes" : "no"))
            if !setting.notices.isEmpty { context.print(session.render(setting.notices)) }
            switch await daemon?() {
            case nil:
                break
            case .reply(let reply):
                context.print("Signed in: " + clean(reply.server ?? "no"))
                if reply.needsSignOut {
                    context.print("The server changed. Sign out in Aviary and sign in again.")
                }
            case .unavailable:
                context.print(
                    "The Aviary daemon does not run, so the sign-in state is not shown.")
            }
            return ExitStatus.valid
        }
    }

    /// `aviary config policy`.
    struct Policy: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show the policy in force: its source, path, id, version and SHA-384.")

        @OptionGroup var rootOption: RootOption

        /// What the daemon says of a server's policy (ADR 0015).
        enum DaemonAnswer: Sendable {
            case reply(ServerPolicyReply)
            case unavailable(String)
        }

        func perform(in context: CLIContext) async -> Int32 {
            let root = rootOption.configRoot(in: context)
            var ask: (@Sendable () async -> DaemonAnswer)?
            if Self.daemonServes(root, context: context) {
                ask = { await Self.askDaemon(context: context) }
            }
            return await perform(in: context, daemon: ask)
        }

        /// `daemon` is nil for a configuration root that no daemon serves.
        func perform(in context: CLIContext, daemon: (@Sendable () async -> DaemonAnswer)?)
            async -> Int32
        {
            let session = ConfigSession(context: context, root: rootOption.configRoot(in: context))
            switch await daemon?() {
            case nil:
                return showOwn(in: context, session: session)
            case .reply(let reply):
                guard reply.server != nil || reply.unreadable || reply.signInRequired else {
                    return showOwn(in: context, session: session)
                }
                return show(reply, in: context)
            case .unavailable(let reason):
                let status = showOwn(in: context, session: session)
                context.print(
                    "The Aviary daemon does not run, so a server's policy is not shown: "
                        + SafeText.clean(reason, keepNewlines: false))
                return status
            }
        }

        static func daemonServes(_ root: ConfigRoot, context: CLIContext) -> Bool {
            #if DEBUG
                if let moved = context.environment["AVIARY_ROOT"], !moved.isEmpty {
                    return root.path == context.absolutePath(moved)
                }
            #endif
            return root.path == ConfigRoot(homeDirectory: NSHomeDirectory()).path
        }

        static func askDaemon(context: CLIContext) async -> DaemonAnswer {
            var launcher = DaemonLauncher.live(
                environment: context.environment, homeDirectory: context.homeDirectory,
                currentDirectory: context.currentDirectory)
            // The command only reads: it does not open the app.
            launcher.mode = .retryOnly
            launcher.wait = 3
            switch await launcher.connect() {
            case .failure(let failure):
                return .unavailable(failure.reason)
            case .success(let connection):
                defer { connection.close() }
                do {
                    return .reply(try await connection.serverPolicy())
                } catch {
                    return .unavailable((error as? AviaryError)?.message ?? "\(error)")
                }
            }
        }

        /// The server's words are untrusted: each is cleaned before it reaches the terminal.
        private func show(_ reply: ServerPolicyReply, in context: CLIContext) -> Int32 {
            func clean(_ text: String) -> String { SafeText.clean(text, keepNewlines: false) }
            func time(_ microseconds: Int64) -> String {
                Date(timeIntervalSince1970: Double(microseconds) / 1_000_000)
                    .formatted(.iso8601)
            }
            if let server = reply.server { context.print("Server: \(clean(server))") }
            if reply.offersNone {
                context.print(
                    reply.id == nil
                        ? "The server holds no policy."
                        : "The server no longer offers a policy; the last one stays in force.")
            }
            if let refused = reply.lastRefusal {
                context.print("Last document refused. \(clean(refused))")
            }
            for document in reply.documents {
                context.print("")
                let from =
                    switch document.source {
                    case "server": "server"
                    case "system": "system"
                    default: "own (set by you)"
                    }
                context.print("Source: " + from)
                context.print("Id: \(clean(document.id))")
                context.print("Version: \(document.version)")
                context.print("SHA-384: \(clean(document.sha384))")
                if let fetched = document.fetchedAt { context.print("Fetched: \(time(fetched))") }
            }
            context.print("")
            if let refusal = reply.refusal {
                context.printError(clean(refusal))
                return ExitStatus.invalid
            }
            guard !reply.documents.isEmpty else {
                context.print("No policy.")
                return ExitStatus.valid
            }
            context.print(
                reply.documents.count > 1
                    ? "In force, the stricter value of each key:" : "In force:")
            for rule in reply.rules { context.print("  " + clean(rule)) }
            return ExitStatus.valid
        }

        private func showOwn(in context: CLIContext, session: ConfigSession) -> Int32 {
            switch session.loader.load().policy {
            case .none(let notices):
                context.print("No policy.")
                printNotices(notices, session)
                return ExitStatus.valid
            case .active(let policy):
                let from =
                    switch policy.source {
                    case .system: "system"
                    case .person: "own (set by you)"
                    case .server: "server"
                    }
                context.print("Source: " + from)
                context.print("Path: \(session.shown(policy.path))")
                context.print("Id: \(policy.document.id)")
                context.print("Version: \(policy.document.version)")
                context.print("SHA-384: \(policy.sha384)")
                printNotices(
                    policy.notices
                        + AgentCatalog.offerWarnings(policy.document, context: context),
                    session)
                return ExitStatus.valid
            case .refused(_, let message, let notices):
                context.printError(message)
                printNotices(notices, session)
                return ExitStatus.invalid
            case .invalid(let path, let diagnostics, let notices):
                context.printError(
                    "The policy at \(session.shown(path)) is not valid; no new run starts.")
                context.printError(session.render(diagnostics))
                printNotices(notices, session)
                return ExitStatus.invalid
            }
        }

        private func printNotices(_ notices: [Diagnostic], _ session: ConfigSession) {
            guard !notices.isEmpty else { return }
            session.context.print(session.render(notices))
        }
    }

    /// `aviary config keys [--json]`.
    struct Keys: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "List every key of class policy or preference: default, allowed values, "
                + "list rule and where its value comes from.")

        @Flag(help: "Print the keys as JSON. Default: off, a table by group is printed.")
        var json = false

        @Flag(
            name: .customLong("built-in"),
            help: ArgumentHelp(
                "Print the built-in lists (protected patterns, excluded files, VM-local "
                    + "folders, blocked countries) instead of the keys. Default: off."))
        var builtIn = false

        @OptionGroup var rootOption: RootOption

        func perform(in context: CLIContext) async -> Int32 {
            if builtIn {
                if json {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    guard let data = try? encoder.encode(BuiltInListing.current) else {
                        return ExitStatus.failure
                    }
                    context.print(String(decoding: data, as: UTF8.self))
                } else {
                    for line in BuiltInListing.current.lines { context.print(line) }
                }
                return ExitStatus.valid
            }
            let session = ConfigSession(context: context, root: rootOption.configRoot(in: context))
            let resolver = RunConfigResolver(loader: session.loader)
            let rows = ConfigKeyRows.make(snapshot: session.loader.load(), resolver: resolver).rows
            let entries = ConfigKeyListing.entries(
                rows: rows, builtIn: ConfigKeyRows.builtInDefaults(resolver: resolver))
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                guard let data = try? encoder.encode(entries) else { return ExitStatus.failure }
                context.print(String(decoding: data, as: UTF8.self))
                return ExitStatus.valid
            }
            var group: String?
            for entry in entries {
                if entry.group != group {
                    if group != nil { context.print("") }
                    context.print(entry.group)
                    group = entry.group
                }
                context.print("  " + entry.line)
            }
            return ExitStatus.valid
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
