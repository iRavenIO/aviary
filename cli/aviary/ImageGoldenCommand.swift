import ArgumentParser
import AviaryKit
import Darwin
import Foundation
import Synchronization

/// `aviary image golden new, edit, list, tag, delete` (premium plan E, task E7a).
///
/// A golden image is an image the person prepares by hand in a session VM (code name: custom
/// image). `new` and `edit` open a root shell in the session; when the shell ends the command
/// asks whether to create the golden image. Every text from the daemon passes `SafeText`.
struct ImageGoldenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "golden",
        abstract: "Make, list, tag and delete golden images: images you prepare by hand.",
        discussion: """
            new and edit open a root shell in a VM with a copy of the project. Install what the \
            agent needs, then leave the shell. Aviary then asks whether to create the golden \
            image; --yes creates it without asking. The project copy is never part of the image.
            """,
        subcommands: [New.self, Edit.self, List.self, Tag.self, Delete.self])
}

/// What the golden image commands share.
enum GoldenImageClient {
    /// The agent option of every golden image command that names an agent.
    static func checkAgent(_ agent: String, context: CLIContext) -> Bool {
        do throws(AviaryError) {
            try CustomImageLimits.checkAgentId(agent)
            return true
        } catch {
            context.printError(RunText.prefix + error.message)
            return false
        }
    }

    /// A golden image id typed by the person, or nil after printing why it is not one.
    static func imageId(_ text: String, context: CLIContext) -> CustomImageID? {
        guard let id = CustomImageID(rawValue: text) else {
            context.printError(RunText.prefix + "that is not a golden image id (cimg_...).")
            return nil
        }
        return id
    }

    /// A tag typed by the person, checked by the one tag rule before any call.
    static func tag(_ text: String, context: CLIContext) -> CustomImageTag? {
        guard let tag = CustomImageTag(text) else {
            context.printError(RunText.prefix + CustomImageTag.ruleMessage)
            return nil
        }
        return tag
    }

    /// `bytes` as a short size: `512 MB`, `1.5 GB`.
    static func size(_ bytes: Int64) -> String {
        let megabytes = Double(max(bytes, 0)) / 1_000_000
        if megabytes < 1000 { return String(format: "%.0f MB", megabytes) }
        return String(format: "%.1f GB", megabytes / 1000)
    }

    /// The minor and patch of a version text `v0.<minor>.<patch>`; (-1, -1) for other text.
    static func versionOrder(_ version: String) -> (Int, Int) {
        let parts = version.dropFirst().split(separator: ".").map { Int($0) }
        guard version.hasPrefix("v"), parts.count == 3, let minor = parts[1], let patch = parts[2]
        else { return (-1, -1) }
        return (minor, patch)
    }

    /// The newest version (highest minor, then patch) of `images` with `tag`.
    static func newest(
        _ images: [CustomImageSummary], tag: CustomImageTag
    ) -> CustomImageSummary? {
        images.filter { $0.tag == tag }.max { lhs, rhs in
            let (l, r) = (versionOrder(lhs.version), versionOrder(rhs.version))
            return l != r ? l < r : lhs.createdAt < rhs.createdAt
        }
    }
}

/// A signal source that remembers a termination or a hangup before it passes the signal on, so
/// the command knows the shell ended because the command was told to stop.
final class GoldenSignalWatch: SessionSignalSource, @unchecked Sendable {
    private let inner: any SessionSignalSource
    private let seen = Mutex<SessionSignal?>(nil)

    init(_ inner: any SessionSignalSource) { self.inner = inner }

    var stopSignal: SessionSignal? { seen.withLock { $0 } }

    func start(_ deliver: @escaping @Sendable (SessionSignal) -> Void) {
        inner.start { [self] signal in
            if signal == .terminate || signal == .hangUp {
                self.seen.withLock { if $0 == nil { $0 = signal } }
            }
            deliver(signal)
        }
    }

    func stop() { inner.stop() }
}

/// The session of `new` and `edit`: wait until it is ready, the shell, the question, Create.
struct GoldenImageSession {
    var request: StartImageSessionRequest
    var yes: Bool
    var connection: DaemonConnection
    var context: CLIContext
    var services: ImageServices

    /// The sentence printed before the shell opens.
    static let shellHint =
        "Aviary \u{25B8} A root shell in the golden image session. Install what the agent needs, "
        + "then leave the shell with exit."

    func run() async -> Int32 {
        let id: BuildID
        do {
            let waiting = Waiting("Starting the golden image session", context: context)
            defer { waiting.end() }
            id = try await connection.startImageSession(request).sessionId
        } catch {
            return ImageClient.failResult(error, context: context)
        }
        if let status = await waitUntilReady(id) { return status }
        return await shell(id)
    }

    /// Nil once the session is ready; else the exit status after printing why.
    private func waitUntilReady(_ id: BuildID) async -> Int32? {
        let interrupted = Mutex(false)
        let signals = services.signals()
        signals.start { signal in
            if signal != .windowChange { interrupted.withLock { $0 = true } }
        }
        defer { signals.stop() }
        let waiting = Waiting("Starting the golden image session", context: context)
        defer { waiting.end() }
        while true {
            if interrupted.withLock({ $0 }) {
                waiting.end()
                return await cancel(id, status: ImageClient.stopped)
            }
            waiting.tick()
            let status: ImageSessionStatusReply
            do {
                status = try await connection.imageSessionStatus(id)
            } catch {
                waiting.end()
                try? await connection.cancelImageSession(id)
                return ImageClient.failResult(error, context: context)
            }
            switch status.state {
            case .ready: return nil
            case .starting:
                await ImageClient.pause(
                    services.pollInterval, until: { interrupted.withLock { $0 } })
            case .failed, .done, .sealing:
                waiting.end()
                let why = status.message.map { SafeText.clean($0, keepNewlines: false) }
                context.result(
                    .failure,
                    "the golden image session could not start" + (why.map { ": \($0)" } ?? "."))
                try? await connection.cancelImageSession(id)
                return ExitStatus.failure
            }
        }
    }

    /// The shell, then the question and Create. The terminal is restored by `TerminalSession`
    /// on every way out of the shell, before anything else is written.
    private func shell(_ id: BuildID) async -> Int32 {
        let size = RunEnvironment.terminalSize(services.standard)
        let rows = min(
            max(size.rows, ShellLimits.dimension.lowerBound), ShellLimits.dimension.upperBound)
        let columns = min(
            max(size.columns, ShellLimits.dimension.lowerBound), ShellLimits.dimension.upperBound)
        let terminal: FileHandle
        do {
            terminal = try await connection.openImageSessionShell(id, rows: rows, columns: columns)
        } catch {
            try? await connection.cancelImageSession(id)
            return ImageClient.failResult(error, context: context)
        }
        context.printError(Self.shellHint)
        let watch = GoldenSignalWatch(services.signals())
        let session = TerminalSession(
            daemon: terminal.fileDescriptor, standard: services.standard, filterOn: true,
            signals: watch, exitWait: services.exitWait)
        let outcome = await Task.detached { Result { try session.run() } }.value
        try? terminal.close()
        if let signal = watch.stopSignal {
            return await cancel(id, status: 128 + signal.number)
        }
        switch outcome {
        case .failure:
            return await cancel(id, status: ExitStatus.failure, why: "the shell sent bad data.")
        case .success(.daemonGone):
            return await cancel(id, status: ImageClient.unavailable, why: "the shell was cut.")
        case .success(.abandoned(let signal)), .success(.detached(.some(let signal))):
            return await cancel(id, status: 128 + signal.number)
        case .success(.exited), .success(.detached(.none)), .success(.detachKey):
            return await askAndCreate(id)
        }
    }

    /// Asks "Create golden image?" and creates, or cancels the session.
    private func askAndCreate(_ id: BuildID) async -> Int32 {
        guard yes || agrees("Create golden image?") else {
            return await cancel(id, status: ExitStatus.valid, declined: true)
        }
        var allow = false
        while true {
            let reply: CreateCustomImageReply
            do {
                let waiting = Waiting("Creating the golden image", context: context)
                defer { waiting.end() }
                reply = try await connection.createCustomImage(
                    CreateCustomImageRequest(sessionId: id, allowFoundFiles: allow))
            } catch {
                try? await connection.cancelImageSession(id)
                return ImageClient.failResult(error, context: context)
            }
            if let fault = reply.privilegeFault {
                context.result(
                    .failure,
                    "the agent user has root rights in the image ("
                        + SafeText.clean(fault, keepNewlines: false) + "). Nothing was saved.")
                return ExitStatus.failure
            }
            if let image = reply.imageId {
                let version = reply.version.map { SafeText.clean($0, keepNewlines: false) } ?? ""
                context.result(
                    .success,
                    "Created the golden image \(version.isEmpty ? "" : version + " ")"
                        + "(\(image.rawValue)).")
                return ExitStatus.valid
            }
            guard !allow, !reply.foundFiles.isEmpty else {
                try? await connection.cancelImageSession(id)
                context.result(.failure, "the daemon did not create the golden image.")
                return ExitStatus.failure
            }
            context.printError(
                RunText.prefix + "The image holds files that may contain credentials:")
            for file in reply.foundFiles {
                context.printError("  " + SafeText.clean(file, keepNewlines: false))
            }
            // The found files always need the person's answer; --yes does not cover them.
            guard agrees("Create golden image anyway?") else {
                return await cancel(id, status: ExitStatus.valid, declined: true)
            }
            allow = true
        }
    }

    /// The person's answer: a form at a terminal, else one typed line (y or yes). The end of
    /// input is No.
    private func agrees(_ question: String) -> Bool {
        switch Forms.confirm(question, yes: false, context: context) {
        case .confirmed: return true
        case .declined: return false
        case .cannotAsk:
            context.writeError(question + " [y/N] ")
            let answer = context.readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
            return answer == "y" || answer == "yes"
        }
    }

    /// Cancels the session and returns `status`.
    private func cancel(
        _ id: BuildID, status: Int32, why: String? = nil, declined: Bool = false
    ) async -> Int32 {
        do {
            try await connection.cancelImageSession(id)
        } catch {
            context.result(
                .failure,
                "the golden image session could not be cancelled: "
                    + SafeText.clean("\(error)", keepNewlines: false))
            return status == ExitStatus.valid ? ExitStatus.failure : status
        }
        if declined {
            context.result(.warning, "No golden image was made; the session was cancelled.")
        } else {
            context.result(
                .warning, "The golden image session was cancelled" + (why.map { ": \($0)" } ?? "."))
        }
        return status
    }
}

extension ImageGoldenCommand {
    /// `aviary image golden new [--tag <tag>] [--agent <id>] [--yes]`.
    struct New: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Open a session from the base image and create a new golden image.")

        @Option(
            name: [.customShort("a"), .long],
            help: ArgumentHelp("The agent the golden image is for.", valueName: "id"),
            completion: .agentIds)
        var agent: String = AgentCatalog.defaultAgent
        @Option(
            name: .long,
            help: ArgumentHelp(
                "The tag of the new series: a to z, 0 to 9, '.', '_' or '-', at most 32.",
                valueName: "tag"))
        var tag: String?
        @Flag(name: [.customShort("y"), .long], help: "Create the image without asking.")
        var yes = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: ImageServices) async -> Int32 {
            guard GoldenImageClient.checkAgent(agent, context: context) else {
                return ExitStatus.usage
            }
            var checked: CustomImageTag?
            if let tag {
                guard let made = GoldenImageClient.tag(tag, context: context) else {
                    return ExitStatus.usage
                }
                checked = made
            }
            let request: StartImageSessionRequest
            do throws(AviaryError) {
                request = try StartImageSessionRequest(
                    projectRoot: ImageClient.projectRoot(context), agentId: agent, mode: .new,
                    tag: checked)
            } catch {
                context.printError(RunText.prefix + error.message)
                return ExitStatus.usage
            }
            let (made, status) = await ImageClient.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            return await GoldenImageSession(
                request: request, yes: yes, connection: connection, context: context,
                services: services
            ).run()
        }
    }

    /// `aviary image golden edit <tag|id> [--agent <id>] [--yes]`.
    struct Edit: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Open a session from a golden image and create its next version.")

        @Argument(
            help: ArgumentHelp(
                "The golden image to start from: its id, or a tag for the newest version with "
                    + "that tag.",
                valueName: "tag-or-id"),
            completion: .goldenImageTagsAndIds)
        var image: String
        @Option(
            name: [.customShort("a"), .long],
            help: ArgumentHelp("The agent the golden image is for.", valueName: "id"),
            completion: .agentIds)
        var agent: String = AgentCatalog.defaultAgent
        @Flag(name: [.customShort("y"), .long], help: "Create the image without asking.")
        var yes = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: ImageServices) async -> Int32 {
            guard GoldenImageClient.checkAgent(agent, context: context) else {
                return ExitStatus.usage
            }
            let root = ImageClient.projectRoot(context)
            do throws(AviaryError) {
                try CustomImageLimits.checkProjectRoot(root)
            } catch {
                context.printError(RunText.prefix + error.message)
                return ExitStatus.usage
            }
            let id = CustomImageID(rawValue: image)
            let tag = id == nil ? CustomImageTag(image) : nil
            guard id != nil || tag != nil else {
                context.printError(
                    RunText.prefix + "give a golden image id (cimg_...) or a tag. "
                        + CustomImageTag.ruleMessage)
                return ExitStatus.usage
            }
            let (made, status) = await ImageClient.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            let source: CustomImageID
            if let id {
                source = id
            } else if let tag {
                do {
                    let images = try await connection.listCustomImages(
                        ListCustomImagesRequest(projectRoot: root, agentId: agent))
                    guard let found = GoldenImageClient.newest(images, tag: tag) else {
                        context.printError(
                            RunText.prefix + "No golden image has the tag \(tag.rawValue) for "
                                + "this project and agent.")
                        return ExitStatus.usage
                    }
                    source = found.id
                } catch {
                    return ImageClient.fail(error, context: context)
                }
            } else {
                return ExitStatus.usage
            }
            let request: StartImageSessionRequest
            do throws(AviaryError) {
                request = try StartImageSessionRequest(
                    projectRoot: root, agentId: agent, mode: .edit, sourceId: source)
            } catch {
                context.printError(RunText.prefix + error.message)
                return ExitStatus.usage
            }
            return await GoldenImageSession(
                request: request, yes: yes, connection: connection, context: context,
                services: services
            ).run()
        }
    }

    /// `aviary image golden list [--all] [--agent <id>]`.
    struct List: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the golden images of the project.")

        @Option(
            name: [.customShort("a"), .long],
            help: ArgumentHelp(
                "Only the golden images of this agent. Default: every agent.", valueName: "id"),
            completion: .agentIds)
        var agent: String?
        @Flag(name: .long, help: "List the golden images of every project.")
        var all = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: ImageServices) async -> Int32 {
            if let agent, !GoldenImageClient.checkAgent(agent, context: context) {
                return ExitStatus.usage
            }
            let request: ListCustomImagesRequest
            do throws(AviaryError) {
                request = try ListCustomImagesRequest(
                    projectRoot: all ? nil : ImageClient.projectRoot(context), agentId: agent)
            } catch {
                context.printError(RunText.prefix + error.message)
                return ExitStatus.usage
            }
            let (made, status) = await ImageClient.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let images = try await connection.listCustomImages(request)
                for line in Self.table(images, withProject: all).lines(style: context.style) {
                    context.print(line)
                }
                return ExitStatus.valid
            } catch {
                return ImageClient.fail(error, context: context)
            }
        }

        /// The table; `TextTable` cleans every cell.
        static func table(_ images: [CustomImageSummary], withProject: Bool) -> TextTable {
            let sorted = images.sorted { lhs, rhs in
                if lhs.agentId != rhs.agentId { return lhs.agentId < rhs.agentId }
                if lhs.projectPath != rhs.projectPath { return lhs.projectPath < rhs.projectPath }
                return GoldenImageClient.versionOrder(lhs.version)
                    > GoldenImageClient.versionOrder(rhs.version)
            }
            var columns = [
                TextTable.Column("Agent"), TextTable.Column("Tag"), TextTable.Column("Version"),
                TextTable.Column("Size", alignment: .right), TextTable.Column("Created"),
                TextTable.Column("In use"), TextTable.Column("Id", shrinks: false),
            ]
            if withProject { columns.insert(TextTable.Column("Project"), at: 1) }
            let rows = sorted.map { image in
                var row = [
                    image.agentId, image.tag?.rawValue ?? "-", image.version,
                    GoldenImageClient.size(image.sizeBytes), ImageText.time(image.createdAt),
                    image.inUse ? "yes" : "no", image.id.rawValue,
                ]
                if withProject { row.insert(image.projectPath, at: 1) }
                return row
            }
            guard !rows.isEmpty else {
                return TextTable(
                    columns: [TextTable.Column("")], rows: [["No golden images."]],
                    showsTitles: false)
            }
            return TextTable(columns: columns, rows: rows)
        }
    }

    /// `aviary image golden tag <id> <new-tag>` and `tag <id> --remove`.
    struct Tag: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Rename the tag of a golden image's series, or remove it.")

        @Argument(
            help: ArgumentHelp("The id of a golden image of the series.", valueName: "id"),
            completion: .goldenImageIds)
        var imageId: String
        @Argument(help: ArgumentHelp("The new tag of the series.", valueName: "new-tag"))
        var newTag: String?
        @Flag(name: .long, help: "Remove the tag of the series.")
        var remove = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: ImageServices) async -> Int32 {
            guard let id = GoldenImageClient.imageId(imageId, context: context) else {
                return ExitStatus.usage
            }
            guard (newTag == nil) == remove else {
                context.printError(RunText.prefix + "give a new tag or --remove, not both.")
                return ExitStatus.usage
            }
            var tag: CustomImageTag?
            if let newTag {
                guard let made = GoldenImageClient.tag(newTag, context: context) else {
                    return ExitStatus.usage
                }
                tag = made
            }
            let (made, status) = await ImageClient.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let waiting = Waiting("Renaming the tag", context: context)
                defer { waiting.end() }
                try await connection.renameCustomImageTag(
                    RenameCustomImageTagRequest(imageId: id, newTag: tag))
            } catch {
                return ImageClient.failResult(error, context: context)
            }
            context.result(
                .success,
                tag.map { "The series of \(id.rawValue) has the tag \($0.rawValue)." }
                    ?? "The series of \(id.rawValue) has no tag.")
            return ExitStatus.valid
        }
    }

    /// `aviary image golden delete <id> [--yes]`.
    struct Delete: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete one golden image version.")

        @Argument(
            help: ArgumentHelp("The id of the golden image.", valueName: "id"),
            completion: .goldenImageIds)
        var imageId: String
        @Flag(name: [.customShort("y"), .long], help: "Delete without asking.")
        var yes = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: ImageServices) async -> Int32 {
            guard let id = GoldenImageClient.imageId(imageId, context: context) else {
                return ExitStatus.usage
            }
            let answer = Forms.confirm(
                "Delete the golden image \(id.rawValue)?", yes: yes, context: context)
            guard answer == .confirmed else {
                return Forms.refuse(answer, what: "Deleting a golden image", context: context)
            }
            let (made, status) = await ImageClient.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let waiting = Waiting("Deleting the golden image", context: context)
                defer { waiting.end() }
                try await connection.deleteCustomImage(id)
            } catch {
                return ImageClient.failResult(error, context: context)
            }
            context.result(.success, "Deleted the golden image \(id.rawValue).")
            return ExitStatus.valid
        }
    }
}
