import ArgumentParser
import AviaryKit
import Foundation
import Synchronization

/// `aviary image status, list, logs`.
///
/// The commands ask the daemon through XPC. They no longer read the database or the data
/// folder. `aviary image build` is in `ImageBuildCommand.swift`.
struct ImageCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image",
        abstract: "Show the image status, list image versions and read build logs.",
        subcommands: [Status.self, List.self, Logs.self, Resume.self])
}

/// What the image commands need from the outside, injected so tests use a fake daemon.
struct ImageServices: Sendable {
    var launcher: DaemonLauncher
    var signals: @Sendable () -> any SessionSignalSource
    /// How long the commands wait between two looks at a build (once a second).
    var pollInterval: TimeInterval = 1
    /// The terminal of a golden image session's shell (`aviary image golden new` and `edit`).
    var standard: StandardDescriptors = .process
    /// How long a session's shell may take to end after SIGTERM or SIGHUP was forwarded.
    var exitWait: TimeInterval = 2

    static func live(context: CLIContext) -> ImageServices {
        ImageServices(
            launcher: .live(
                environment: context.environment, homeDirectory: context.homeDirectory,
                currentDirectory: context.currentDirectory),
            signals: { SystemSignalSource() })
    }
}

/// What the four image commands share: the connection, the exit statuses and the text.
enum ImageClient {
    /// The status of a daemon that cannot be reached.
    static let unavailable: Int32 = 75
    /// The status of an image that cannot be built.
    static let notBuilt: Int32 = 69
    /// The status of a build the user stopped.
    static let stopped: Int32 = 130

    /// A connection, or the status to exit with after printing why there is none.
    static func connect(
        _ services: ImageServices, context: CLIContext
    ) async -> (DaemonConnection?, Int32) {
        switch await services.launcher.connect() {
        case .success(let connection): return (connection, ExitStatus.valid)
        case .failure(let failure):
            context.printError(
                RunText.prefix + "the Aviary daemon is not available: "
                    + SafeText.clean(failure.reason, keepNewlines: false))
            return (nil, unavailable)
        }
    }

    /// Prints `error` and returns its exit status: 78, 69, 64, 75 or 70 as for a run.
    static func fail(_ error: any Error, context: CLIContext) -> Int32 {
        if let error = error as? AviaryError {
            context.printError(RunText.prefix + SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        }
        context.printError(RunText.prefix + "the daemon could not answer.")
        return ExitStatus.failure
    }

    /// The project root of the current folder, as `aviary run` finds it.
    static func projectRoot(_ context: CLIContext) -> String {
        RunEnvironment.projectRoot(of: context.currentDirectory, home: context.homeDirectory)
    }

    /// Whether `id` can be a build id: the daemon's `build_` form, bounded and printable.
    static func isBuildId(_ id: String) -> Bool {
        guard id.hasPrefix("build_"), id.utf8.count <= 64 else { return false }
        return id.unicodeScalars.allSatisfy {
            ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x41 && $0.value <= 0x5A)
                || ($0.value >= 0x61 && $0.value <= 0x7A) || $0.value == 0x5F || $0.value == 0x2D
        }
    }

    /// Cuts the log into whole lines so no character or escape sequence is split, and cleans
    /// each line before it reaches a terminal.
    struct LogPrinter {
        private var pending = Data()
        private(set) var printed = 0

        /// The text to write for `bytes`. With `final`, a last line without a break goes too.
        mutating func feed(_ bytes: Data, final: Bool = false) -> String {
            pending.append(bytes)
            var text = ""
            while let cut = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<cut]
                text +=
                    SafeText.clean(String(decoding: line, as: UTF8.self), keepNewlines: false)
                    + "\n"
                pending.removeSubrange(pending.startIndex...cut)
            }
            if final, !pending.isEmpty {
                text +=
                    SafeText.clean(String(decoding: pending, as: UTF8.self), keepNewlines: false)
                    + "\n"
                pending = Data()
            }
            printed += text.utf8.count
            return text
        }
    }

    /// Whether to ask for the next piece of a log at once: the piece holds more than half of
    /// `BuildLogChunk.maxBytes`.
    static func readsOn(_ chunk: BuildLogChunk) -> Bool {
        chunk.bytes.count > BuildLogChunk.maxBytes / 2
    }

    /// Waits `seconds`, in short steps, and stops early when `interrupted` says so.
    static func pause(_ seconds: TimeInterval, until interrupted: @Sendable () -> Bool) async {
        var left = seconds
        while left > 0, !interrupted() {
            let step = min(left, 0.05)
            try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
            left -= step
        }
    }
}

/// Text helpers shared by the commands.
enum ImageText {
    /// `micros` as `2026-11-20 14:03 UTC`.
    static func time(_ micros: EpochMicroseconds?) -> String {
        guard let micros else { return "-" }
        let date = Date(timeIntervalSince1970: Double(micros) / 1_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(
            format: "%04d-%02d-%02d %02d:%02d UTC", c.year!, c.month!, c.day!, c.hour!, c.minute!)
    }

    /// A digest cut for a table: `sha256:` and the first 12 characters.
    static func shortDigest(_ digest: String?) -> String {
        guard let digest else { return "-" }
        let hex = digest.hasPrefix("sha256:") ? String(digest.dropFirst(7)) : digest
        return "sha256:" + hex.prefix(12)
    }

    /// Rows as a table with two spaces between columns; the last column is not padded. The
    /// first row holds the titles. Every cell must already be safe for the terminal.
    static func table(_ rows: [[String]], style: TerminalStyle = .plain) -> [String] {
        guard let first = rows.first else { return [] }
        var widths = [Int](repeating: 0, count: first.count)
        for row in rows {
            for (index, cell) in row.enumerated() { widths[index] = max(widths[index], cell.count) }
        }
        return rows.enumerated().map { number, row in
            row.enumerated().map { index, cell in
                let role =
                    number == 0
                    ? TerminalStyle.Role.heading : CellRole.of(title: first[index], cell: cell)
                let text =
                    index == row.count - 1
                    ? cell : cell.padding(toLength: widths[index], withPad: " ", startingAt: 0)
                return role.map { style.paint(text, $0) } ?? text
            }.joined(separator: "  ")
        }
    }

    /// The words for a status.
    static func label(_ state: ImageDisplayState) -> String {
        switch state {
        case .ready: "Ready"
        case .building: "Building"
        case .outdated: "Outdated"
        case .buildFailed: "Build failed"
        case .missing: "Missing"
        case .inUse: "In use"
        }
    }

    /// Text from the daemon, made safe for one line of a terminal.
    static func safe(_ text: String) -> String { SafeText.clean(text, keepNewlines: false) }
}

extension ImageCommand {
    /// `aviary image status [--agent <id>]`.
    struct Status: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the project's image status, current version and digest.")

        @Option(
            name: [.customShort("a"), .long],
            help: ArgumentHelp(
                "The agent whose image is shown: \(AgentOption.bundledAgents.joined(separator: " or ")). "
                    + "Default: \(AgentOption.firstVersionAgent).",
                valueName: "id"),
            completion: .agentIds)
        var agent: String = AgentOption.firstVersionAgent

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: ImageServices) async -> Int32 {
            if let refusal = AgentOption.showRefusal(agent) {
                context.printError(RunText.prefix + refusal.problem)
                return ExitStatus.usage
            }
            let (made, status) = await ImageClient.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let reply = try await connection.imageStatus(
                    ImageRequest(projectRoot: ImageClient.projectRoot(context), agentId: agent))
                show(reply, in: context)
                return ExitStatus.valid
            } catch {
                return ImageClient.fail(error, context: context)
            }
        }

        private func show(_ reply: ImageStatusReply, in context: CLIContext) {
            let label = ImageText.label(reply.status)
            let role = CellRole.of(title: "State", cell: label)
            context.print("Status: " + (role.map { context.style.paint(label, $0) } ?? label))
            context.print("Project: \(ImageText.safe(reply.projectId))")
            context.print("Agent: \(ImageText.safe(reply.agentId))")
            if let version = reply.current {
                let id = reply.currentImageId.map { " (\(ImageText.safe($0)))" } ?? ""
                context.print("Version: \(version.version)\(id)")
                context.print("Digest: \(version.digest.map(ImageText.safe) ?? "-")")
                context.print("Built: \(ImageText.time(version.builtAt))")
            } else {
                context.print("Version: none")
            }
            context.print("In use: \(reply.inUse)")
            if !reply.outdatedReasons.isEmpty {
                context.print(
                    "Outdated: " + reply.outdatedReasons.map(ImageText.safe).joined(separator: "; ")
                )
            }
            if let build = reply.activeBuild {
                context.print("Build: \(ImageText.safe(build.id)) is \(build.state.rawValue)")
            }
            if reply.status == .buildFailed, let failed = reply.lastEndedBuild {
                let step = failed.failedStep.map { " at step \"\(ImageText.safe($0))\"" } ?? ""
                context.print(
                    "Last build: \(ImageText.safe(failed.id)) \(failed.state.rawValue)\(step)")
            }
            context.print("Runs: " + ImageText.safe(reply.runAction))
        }
    }

    /// `aviary image list`.
    struct List: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "List base images and the project's image versions.")

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: ImageServices) async -> Int32 {
            let (made, status) = await ImageClient.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let images = try await connection.listImages()
                let style = context.listStyle
                context.print(style.title("Base images"))
                for line in Self.table(Self.basesByAgent(images), withProject: false, style: style)
                {
                    context.print(line)
                }
                context.print("")
                context.print(style.title("Project images"))
                let projects = images.filter { $0.kind == .project }.sorted {
                    ($0.agentId, $0.projectId ?? "") < ($1.agentId, $1.projectId ?? "")
                }
                for line in Self.table(projects, withProject: true, style: style) {
                    context.print(line)
                }
                return ExitStatus.valid
            } catch {
                return ImageClient.fail(error, context: context)
            }
        }

        /// One base line per agent, sorted by agent. A base row with no agent
        /// is shown under claude-code; of two lines of one agent the higher version is kept.
        static func basesByAgent(_ images: [ImageSummary]) -> [ImageSummary] {
            var lines: [String: ImageSummary] = [:]
            for image in images where image.kind == .base {
                var line = image
                if line.agentId.isEmpty { line.agentId = AgentOption.firstVersionAgent }
                if let kept = lines[line.agentId], kept.version >= line.version { continue }
                lines[line.agentId] = line
            }
            return lines.keys.sorted().compactMap { lines[$0] }
        }

        // The daemon lists the current line of every project, so the table
        // names the project; the old table of every version needs a method the daemon lacks.
        private static func table(
            _ images: [ImageSummary], withProject: Bool, style: TerminalStyle
        ) -> [String] {
            guard !images.isEmpty else { return ["  none"] }
            var rows = [
                (withProject ? ["Project"] : []) + [
                    "Agent", "Version", "State", "Digest", "Built",
                ]
            ]
            for item in images {
                rows.append(
                    (withProject ? [ImageText.safe(item.projectId ?? "-")] : []) + [
                        ImageText.safe(item.agentId),
                        item.version == 0 ? "-" : String(item.version),
                        ImageText.label(item.status), ImageText.shortDigest(item.digest),
                        ImageText.time(item.builtAt),
                    ])
            }
            return ImageText.table(rows, style: style)
        }
    }

    /// `aviary image logs [<build-id>] [-f]`.
    struct Resume: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Resume a build that is paused because the log could not be written.")

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: ImageServices) async -> Int32 {
            let (made, status) = await ImageClient.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                if let problem = try await connection.resumeLog().problem {
                    context.printError(
                        RunText.prefix + "the log still cannot be written: \(problem)")
                    return ExitStatus.failure
                }
                context.print("The log works; what was paused for it goes on.")
                return ExitStatus.valid
            } catch {
                context.printError(
                    RunText.prefix + ((error as? AviaryError)?.message ?? "\(error)"))
                return ExitStatus.failure
            }
        }
    }

    struct Logs: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print or follow a build log.")

        @Argument(
            help: ArgumentHelp(
                "The id of the build. Default: the latest build of the project's image.",
                valueName: "build"),
            completion: .buildIds)
        var buildID: String?

        @Flag(
            name: .shortAndLong,
            help: "Follow the log until the build ends. Default: off, the log so far is printed.")
        var follow = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: ImageServices) async -> Int32 {
            if let buildID, !ImageClient.isBuildId(buildID) {
                context.printError(RunText.prefix + "that is not a build id")
                return ExitStatus.usage
            }
            let (made, status) = await ImageClient.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                guard let id = try await find(connection, context: context) else {
                    return ExitStatus.usage
                }
                return try await print(id, connection: connection, context: context, services)
            } catch {
                return ImageClient.fail(error, context: context)
            }
        }

        /// The build to show, or `nil` after printing why there is none.
        private func find(_ connection: DaemonConnection, context: CLIContext) async throws
            -> String?
        {
            if let buildID { return buildID }
            let builds = try await connection.listBuilds(
                BuildListRequest(
                    projectRoot: ImageClient.projectRoot(context),
                    agentId: AgentOption.firstVersionAgent, kind: .project))
            // Spec is silent on the order of the list. Build ids are ULIDs, so the greatest is
            // the latest.
            guard let latest = builds.map(\.id).max() else {
                context.printError(
                    RunText.prefix + "No build exists for this project\n"
                        + "  run: aviary image build")
                return nil
            }
            return latest
        }

        private func print(
            _ id: String, connection: DaemonConnection, context: CLIContext,
            _ services: ImageServices
        ) async throws -> Int32 {
            var offset = 0
            var printer = ImageClient.LogPrinter()
            while true {
                let chunk = try await connection.readBuildLog(id, offset: offset)
                let ended = chunk.ended
                context.writeOutput(printer.feed(chunk.bytes, final: ended))
                let moved = chunk.nextOffset > offset
                offset = max(offset, chunk.nextOffset)
                if ended { break }
                // A large piece means more may wait; ask again at once.
                if moved && ImageClient.readsOn(chunk) { continue }
                // Without follow, read on to the end of what the log holds now: a piece cut
                // back to a line end is no sign that the end was reached.
                if !follow {
                    if moved { continue }
                    break
                }
                await ImageClient.pause(services.pollInterval, until: { false })
            }
            if !follow {
                context.writeOutput(printer.feed(Data(), final: true))
            }
            if printer.printed == 0 {
                context.printError(
                    "The build \(SafeText.clean(id, keepNewlines: false)) has no log yet.")
            }
            return ExitStatus.valid
        }
    }
}
