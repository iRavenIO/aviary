import ArgumentParser
import AviaryKit
import Foundation

/// `aviary memory`: the memory each agent keeps per project,
/// the links that give projects one shared notebook, and the proposals an ended run offers to
/// a notebook. Memory text is written by an agent: every text from the daemon is cleaned
/// before it is printed.
struct MemoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "memory",
        abstract: "Show agent memory, link projects to a shared notebook, and review proposals.",
        discussion: """
            A link gives its projects and agents one shared notebook: each of their runs gets \
            a read-only copy at start. Nothing enters the notebook until you accept a \
            proposal with aviary memory accept.
            """,
        subcommands: [
            List.self, Show.self, Link.self, Unlink.self, Proposals.self, Accept.self,
            Refuse.self, Undo.self,
        ])
}

/// What the memory commands need from the outside, injected so tests use a fake daemon.
struct MemoryServices: Sendable {
    var launcher: DaemonLauncher

    static func live(context: CLIContext) -> MemoryServices {
        MemoryServices(
            launcher: .live(
                environment: context.environment, homeDirectory: context.homeDirectory,
                currentDirectory: context.currentDirectory))
    }

    func connect(context: CLIContext) async -> (DaemonConnection?, Int32) {
        await ImageClient.connect(
            ImageServices(launcher: launcher, signals: { SystemSignalSource() }), context: context)
    }
}

/// A memory command that runs against the daemon.
protocol MemoryDaemonCommand: ContextCommand {
    func run(_ connection: DaemonConnection, in context: CLIContext) async -> Int32
    /// Checks the command line before the daemon is reached; nil when it is valid.
    func check(in context: CLIContext) -> Int32?
}

extension MemoryDaemonCommand {
    func check(in context: CLIContext) -> Int32? { nil }

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: MemoryServices) async -> Int32 {
        if let status = check(in: context) { return status }
        let (made, status) = await services.connect(context: context)
        guard let connection = made else { return status }
        defer { connection.close() }
        return await run(connection, in: context)
    }
}

extension MemoryCommand {
    /// `aviary memory list [--all] [--json]`.
    struct List: MemoryDaemonCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the memory files of each agent, and the links.",
            discussion: """
                By default the list is for the project of the current folder. When no project \
                is recorded for the folder, it falls back to every project.
                """)

        @Flag(help: "Every project, not only the project of the current folder.")
        var all = false

        @Flag(help: "Print the rows, links and notes as JSON. Default: tables.")
        var json = false

        func run(_ connection: DaemonConnection, in context: CLIContext) async -> Int32 {
            var notes: [String] = []
            let overview: MemoryOverviewReply
            let links: MemoryLinksReply
            do {
                if all {
                    overview = try await connection.memoryOverview(MemoryOverviewRequest())
                } else {
                    do {
                        overview = try await connection.memoryOverview(
                            MemoryOverviewRequest(projectRoot: ImageClient.projectRoot(context)))
                    } catch let error as AviaryError where error.code == .notFound {
                        notes.append(MemoryText.noProject)
                        overview = try await connection.memoryOverview(MemoryOverviewRequest())
                    }
                }
                links = try await connection.memoryLinks(MemoryLinksRequest())
            } catch {
                return ImageClient.fail(error, context: context)
            }
            notes += overview.notes
            if json {
                do {
                    context.print(
                        try ListSupport.json(
                            MemoryListJSON(rows: overview.rows, links: links.links, notes: notes)))
                } catch {
                    context.printError(RunText.prefix + "the memory could not be written as JSON.")
                    return ExitStatus.failure
                }
                return ExitStatus.valid
            }
            for line in MemoryText.lines(
                overview.rows, links: links.links, notes: notes, style: context.listStyle)
            {
                context.print(line)
            }
            return ExitStatus.valid
        }
    }

    /// `aviary memory show <path> --agent <id>` or `aviary memory show <file> --link <id>`.
    struct Show: MemoryDaemonCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print one memory file of an agent, or one file of a shared notebook.",
            discussion: """
                The text is printed as plain text, cut at 64 KiB. Examples:

                  aviary memory show .claude/projects/-work/memory/MEMORY.md --agent claude-code
                  aviary memory show notes.md --link mlink_01J...
                """)

        @Argument(
            help: ArgumentHelp(
                "The file's path, as aviary memory list shows it.", valueName: "path"))
        var path: String

        @Option(
            help: ArgumentHelp("The agent, for a file of the current project.", valueName: "id"))
        var agent: String?

        @Option(help: ArgumentHelp("The link, for a file of its shared notebook.", valueName: "id"))
        var link: String?

        func check(in context: CLIContext) -> Int32? {
            guard (agent == nil) != (link == nil) else {
                context.printError(RunText.prefix + MemoryText.showNeedsOne)
                return ExitStatus.usage
            }
            if (try? request(in: context).validate()) == nil {
                context.printError(RunText.prefix + MemoryText.badRequest)
                return ExitStatus.usage
            }
            return nil
        }

        func request(in context: CLIContext) -> ReadMemoryFileRequest {
            if let link { return ReadMemoryFileRequest(linkId: link, path: path) }
            return ReadMemoryFileRequest(
                projectRoot: ImageClient.projectRoot(context), agentId: agent ?? "", path: path)
        }

        func run(_ connection: DaemonConnection, in context: CLIContext) async -> Int32 {
            let reply: MemoryFileReply
            do {
                reply = try await connection.readMemoryFile(request(in: context))
            } catch {
                return ImageClient.fail(error, context: context)
            }
            for line in MemoryText.textLines(reply.text) { context.print(line) }
            if reply.truncated {
                context.printError(
                    "The file holds \(reply.sizeBytes) bytes; only its start is printed.")
            }
            return ExitStatus.valid
        }
    }

    /// `aviary memory link --member <agent@folder> ... [--link <id>] [--confirm-project <folder>]`.
    struct Link: MemoryDaemonCommand {
        static let configuration = CommandConfiguration(
            abstract: "Make a link between agents and projects, or change its members.",
            discussion: """
                A member is <agent>@<folder> for one agent of a project, or <folder> for every \
                agent of the project, also agents that have not run there yet. A link needs at \
                least two members. A link between projects shares memory between them: name \
                every project it joins once more with --confirm-project. Examples:

                  aviary memory link --member claude-code@. --member codex@.
                  aviary memory link --member ~/web --member ~/api \\
                    --confirm-project ~/web --confirm-project ~/api
                """)

        @Option(
            name: .customLong("member"),
            help: ArgumentHelp(
                "<agent>@<folder> or <folder>. Give it once per member.", valueName: "member"))
        var members: [String] = []

        @Option(help: ArgumentHelp("Change the members of this link.", valueName: "id"))
        var link: String?

        @Option(
            name: .customLong("confirm-project"),
            help: ArgumentHelp(
                "A project folder the link may share memory with. Needed for every project of a link between projects.",
                valueName: "folder"))
        var confirmProjects: [String] = []

        func check(in context: CLIContext) -> Int32? {
            guard let parsed = parsedMembers(in: context), parsed.count >= 2 else {
                context.printError(RunText.prefix + MemoryText.badMembers)
                return ExitStatus.usage
            }
            let projects = MemoryText.projects(of: parsed)
            if projects.count > 1 {
                let confirmed = Set(confirmProjects.map { MemoryText.root($0, in: context) })
                guard confirmed == Set(projects) else {
                    context.printError(RunText.prefix + MemoryText.confirmProjects(projects))
                    return ExitStatus.usage
                }
            }
            if (try? request(parsed, projects: projects).validate()) == nil {
                context.printError(RunText.prefix + MemoryText.badRequest)
                return ExitStatus.usage
            }
            return nil
        }

        func parsedMembers(in context: CLIContext) -> [MemoryLinkMemberRow]? {
            var out: [MemoryLinkMemberRow] = []
            for text in members {
                guard let member = MemoryText.member(text, in: context) else { return nil }
                out.append(member)
            }
            return out
        }

        func request(_ members: [MemoryLinkMemberRow], projects: [String]) -> SetMemoryLinkRequest {
            SetMemoryLinkRequest(
                linkId: link, members: members,
                confirmedProjects: projects.count > 1 ? projects : [])
        }

        func run(_ connection: DaemonConnection, in context: CLIContext) async -> Int32 {
            let parsed = parsedMembers(in: context) ?? []
            let done: MemoryLinkDone
            do {
                done = try await connection.setMemoryLink(
                    request(parsed, projects: MemoryText.projects(of: parsed)))
            } catch {
                return ImageClient.fail(error, context: context)
            }
            let id = ImageText.safe(done.linkId ?? link ?? "")
            context.print(
                (link == nil ? "Made the link \(id)" : "Changed the link \(id)")
                    + ". Its runs get the shared notebook from their next start.")
            return ExitStatus.valid
        }
    }

    /// `aviary memory unlink <link-id>`.
    struct Unlink: MemoryDaemonCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a link and its shared notebook. Each project keeps its own memory.")

        @Argument(help: ArgumentHelp("The link, as aviary memory list shows it.", valueName: "id"))
        var id: String

        func check(in context: CLIContext) -> Int32? {
            guard MemoryLinkID(rawValue: id) != nil else {
                context.printError(RunText.prefix + MemoryText.badLink)
                return ExitStatus.usage
            }
            return nil
        }

        func run(_ connection: DaemonConnection, in context: CLIContext) async -> Int32 {
            do {
                _ = try await connection.setMemoryLink(
                    SetMemoryLinkRequest(linkId: id, members: []))
            } catch {
                return ImageClient.fail(error, context: context)
            }
            context.print("Removed the link \(id) and its shared notebook.")
            return ExitStatus.valid
        }
    }

    /// `aviary memory proposals [--link <id>] [--all]`.
    struct Proposals: MemoryDaemonCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the changes runs offer to a shared notebook, with their exact text.",
            discussion: """
                Each proposal shows its check code. Accept it with \
                aviary memory accept <id> --check <code>: when the proposal or the notebook \
                changed since you saw it, the accept is refused.
                """)

        @Option(help: ArgumentHelp("Only the proposals of this link.", valueName: "id"))
        var link: String?

        @Flag(help: "Accepted and refused proposals too. Default: open ones only.")
        var all = false

        func check(in context: CLIContext) -> Int32? {
            if let link, MemoryLinkID(rawValue: link) == nil {
                context.printError(RunText.prefix + MemoryText.badLink)
                return ExitStatus.usage
            }
            return nil
        }

        func run(_ connection: DaemonConnection, in context: CLIContext) async -> Int32 {
            let reply: MemoryProposalsReply
            do {
                reply = try await connection.memoryProposals(
                    MemoryProposalsRequest(linkId: link, includeDecided: all))
            } catch {
                return ImageClient.fail(error, context: context)
            }
            let shown = reply.proposals.filter { all || $0.state == .open }
            if shown.isEmpty {
                context.print(context.style.empty("No memory proposal waits for review."))
            }
            for (index, row) in shown.enumerated() {
                if index > 0 { context.print("") }
                for line in MemoryText.proposal(row) { context.print(line) }
            }
            return ExitStatus.valid
        }
    }

    /// `aviary memory accept <id> --check <code> [--confirm-token-like]`.
    struct Accept: MemoryDaemonCommand {
        static let configuration = CommandConfiguration(
            abstract: "Accept a proposal: its text is written to the shared notebook.")

        @Argument(
            help: ArgumentHelp(
                "The proposal, as aviary memory proposals shows it.", valueName: "id"))
        var id: String

        @Option(
            name: .customLong("check"),
            help: ArgumentHelp("The check code aviary memory proposals showed.", valueName: "code"))
        var code: String

        @Flag(help: "Accept a text that looks like it holds a token or key.")
        var confirmTokenLike = false

        func check(in context: CLIContext) -> Int32? {
            MemoryText.checkProposal(id, in: context)
        }

        func run(_ connection: DaemonConnection, in context: CLIContext) async -> Int32 {
            let row: MemoryProposalRow
            switch await MemoryText.find(id, connection, context) {
            case .found(let found): row = found
            case .failed(let status): return status
            }
            guard MemoryText.checkCode(row) == code else {
                context.printError(RunText.prefix + MemoryText.changed)
                return ExitStatus.failure
            }
            if row.tokenLike && !confirmTokenLike {
                context.printError(RunText.prefix + MemoryText.tokenLike)
                return ExitStatus.usage
            }
            return await MemoryText.decide(
                row, .approve, confirmTokenLike: confirmTokenLike, connection, context,
                done: "Accepted. The notebook file \(ImageText.safe(row.path)) now holds the text.")
        }
    }

    /// `aviary memory refuse <id>`.
    struct Refuse: MemoryDaemonCommand {
        static let configuration = CommandConfiguration(
            abstract: "Refuse a proposal: the shared notebook stays as it is.")

        @Argument(
            help: ArgumentHelp(
                "The proposal, as aviary memory proposals shows it.", valueName: "id"))
        var id: String

        func check(in context: CLIContext) -> Int32? {
            MemoryText.checkProposal(id, in: context)
        }

        func run(_ connection: DaemonConnection, in context: CLIContext) async -> Int32 {
            switch await MemoryText.find(id, connection, context) {
            case .found(let row):
                return await MemoryText.decide(
                    row, .discard, confirmTokenLike: false, connection, context,
                    done: "Refused. Undo it with aviary memory undo \(id).")
            case .failed(let status): return status
            }
        }
    }

    /// `aviary memory undo <id>`.
    struct Undo: MemoryDaemonCommand {
        static let configuration = CommandConfiguration(
            abstract: "Take back an accept or a refusal: the proposal is open again.")

        @Argument(
            help: ArgumentHelp(
                "The proposal, as aviary memory proposals --all shows it.", valueName: "id"))
        var id: String

        func check(in context: CLIContext) -> Int32? {
            MemoryText.checkProposal(id, in: context)
        }

        func run(_ connection: DaemonConnection, in context: CLIContext) async -> Int32 {
            switch await MemoryText.find(id, connection, context) {
            case .found(let row):
                return await MemoryText.decide(
                    row, .undo, confirmTokenLike: false, connection, context,
                    done: "The proposal is open again.")
            case .failed(let status): return status
            }
        }
    }
}

/// The JSON of `aviary memory list --json`.
struct MemoryListJSON: Encodable {
    var rows: [MemoryAgentRow]
    var links: [MemoryLinkRow]
    var notes: [String]
}

/// The words and helpers of the memory commands.
enum MemoryText {
    static let noProject =
        "No project is recorded for this folder, so the list holds every project."
    static let showNeedsOne = "give either --agent or --link."
    static let badRequest =
        "the path, agent or link is not valid. Use what aviary memory list shows."
    static let badMembers =
        "give at least two members, each as <agent>@<folder> or <folder>."
    static let badLink = "the link id is not valid. Use what aviary memory list shows."
    static let badProposal =
        "the proposal id is not valid. Use what aviary memory proposals shows."
    static let changed =
        "the proposal or its notebook changed since it was shown, so nothing was written. "
        + "Run aviary memory proposals and look at it again."
    static let tokenLike =
        "this text looks like it holds a token or key. Read it again with aviary memory "
        + "proposals; to accept it anyway, add --confirm-token-like."

    static func confirmProjects(_ projects: [String]) -> String {
        "this link shares memory between projects: memory of one can reach the others. "
            + "Confirm each project with --confirm-project: "
            + projects.map(ImageText.safe).joined(separator: ", ") + "."
    }

    /// The project root of `folder`, relative to the current folder, as `aviary run` finds it.
    static func root(_ folder: String, in context: CLIContext) -> String {
        let expanded =
            folder == "~"
            ? context.homeDirectory
            : folder.hasPrefix("~/")
                ? context.homeDirectory + "/" + folder.dropFirst(2) : folder
        let absolute =
            expanded.hasPrefix("/") ? expanded : context.currentDirectory + "/" + expanded
        let standard = URL(fileURLWithPath: absolute).standardizedFileURL.path
        return RunEnvironment.projectRoot(of: standard, home: context.homeDirectory)
    }

    /// `<agent>@<folder>` or `<folder>` (every agent); nil when it is not valid.
    static func member(_ text: String, in context: CLIContext) -> MemoryLinkMemberRow? {
        var agent = MemoryLinkMemberRow.allAgents
        var folder = text
        if let at = text.firstIndex(of: "@"), MemoryLimits.isMemberAgent(String(text[..<at])) {
            agent = String(text[..<at])
            folder = String(text[text.index(after: at)...])
        }
        guard !folder.isEmpty else { return nil }
        return MemoryLinkMemberRow(projectRoot: root(folder, in: context), agentId: agent)
    }

    static func projects(of members: [MemoryLinkMemberRow]) -> [String] {
        var seen = Set<String>()
        return members.map(\.projectRoot).filter { seen.insert($0).inserted }
    }

    /// The short code of what a person saw: the first 12 characters of the text's hash and of
    /// the notebook file's hash.
    static func checkCode(_ row: MemoryProposalRow) -> String {
        ImageText.safe(String(row.textHash.prefix(12)) + "-" + String(row.baseHash.prefix(12)))
    }

    /// The text of a file, one cleaned line each, so no line can pass for a line of the CLI.
    static func textLines(_ text: String) -> [String] {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
            SafeText.clean(String($0), keepNewlines: false)
        }
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    static func member(_ member: MemoryLinkMemberRow) -> String {
        let who = member.agentId == MemoryLinkMemberRow.allAgents ? "every agent" : member.agentId
        return ImageText.safe("\(who)@\(member.projectRoot)")
    }

    /// The memory table, then the links table, then the notes.
    static func lines(
        _ rows: [MemoryAgentRow], links: [MemoryLinkRow], notes: [String],
        style: TerminalStyle = .plain
    ) -> [String] {
        var out: [String] = []
        if rows.isEmpty {
            out.append(style.empty("No agent memory found."))
        } else {
            var table = [["Project", "Agent", "File", "Size"]]
            for row in rows {
                let project = ImageText.safe(
                    row.projectName.isEmpty ? row.projectRoot : row.projectName)
                let agent = ImageText.safe(row.agentId)
                if row.files.isEmpty { table.append([project, agent, "-", "-"]) }
                for file in row.files {
                    table.append([project, agent, ImageText.safe(file.path), "\(file.sizeBytes) B"])
                }
            }
            out += ImageText.table(table, style: style)
        }
        out.append("")
        if links.isEmpty {
            out.append("No memory links.")
        } else {
            var table = [["Link", "Members", "Notebook"]]
            for link in links {
                table.append([
                    ImageText.safe(link.id), link.members.map(member).joined(separator: ", "),
                    link.notebook.isEmpty
                        ? "empty"
                        : link.notebook.map { ImageText.safe($0.path) }.joined(separator: ","),
                ])
            }
            out += ImageText.table(table, style: style)
        }
        if !notes.isEmpty {
            out.append("")
            out += notes.map { "Note: " + ImageText.safe($0) }
        }
        return out
    }

    /// One proposal: its id, state and file, where it comes from, its check code, the token
    /// warning, then its exact text, each line after `| `.
    static func proposal(_ row: MemoryProposalRow) -> [String] {
        var out = [
            "\(ImageText.safe(row.id))  \(row.state?.rawValue ?? "unknown")  "
                + "\(ImageText.safe(row.path))  link \(ImageText.safe(row.linkId))",
            "  From run \(ImageText.safe(row.runId)) of \(ImageText.safe(row.agentId)) in "
                + "\(ImageText.safe(row.projectRoot)).",
            "  Check: \(checkCode(row))",
        ]
        if row.tokenLike {
            out.append("  Warning: this text looks like it holds a token or key.")
        }
        out.append("  Text:")
        out += textLines(row.text).map { "  | " + $0 }
        return out
    }

    static func checkProposal(_ id: String, in context: CLIContext) -> Int32? {
        guard MemoryProposalID(rawValue: id) != nil else {
            context.printError(RunText.prefix + badProposal)
            return ExitStatus.usage
        }
        return nil
    }

    enum Found {
        case found(MemoryProposalRow)
        case failed(Int32)
    }

    /// The proposal `id` as the daemon lists it now.
    static func find(_ id: String, _ connection: DaemonConnection, _ context: CLIContext) async
        -> Found
    {
        do {
            let reply = try await connection.memoryProposals(
                MemoryProposalsRequest(includeDecided: true))
            guard let row = reply.proposals.first(where: { $0.id == id }) else {
                return .failed(
                    ImageClient.fail(
                        AviaryError(.notFound, message: "No memory proposal \(id) exists."),
                        context: context))
            }
            return .found(row)
        } catch {
            return .failed(ImageClient.fail(error, context: context))
        }
    }

    /// Sends `decision` with the hashes of `row`; a refusal because something changed says so
    /// plainly.
    static func decide(
        _ row: MemoryProposalRow, _ decision: MemoryProposalDecision, confirmTokenLike: Bool,
        _ connection: DaemonConnection, _ context: CLIContext, done: String
    ) async -> Int32 {
        do {
            _ = try await connection.decideMemoryProposal(
                DecideMemoryProposalRequest(
                    proposalId: row.id, decision: decision, textHash: row.textHash,
                    baseHash: row.baseHash, confirmTokenLike: confirmTokenLike))
        } catch let error as AviaryError where error.code == .conflict {
            context.printError(RunText.prefix + changed)
            return ExitStatus.failure
        } catch {
            return ImageClient.fail(error, context: context)
        }
        context.print(done)
        return ExitStatus.valid
    }
}
