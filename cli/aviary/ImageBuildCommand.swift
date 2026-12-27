import ArgumentParser
import AviaryKit
import Foundation
import Synchronization

/// The `aviary image` group: the three reading commands and `build`.
struct ImageCommands: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image",
        abstract:
            "Show, build and list the project's images, read their build logs and make golden "
            + "images.",
        subcommands: [
            ImageCommand.Status.self, ImageBuildCommand.self, ImageCommand.Logs.self,
            ImageCommand.List.self, ImageCommand.Resume.self, ImageGoldenCommand.self,
        ])
}

extension ExitStatus {
    /// The image cannot be built (69).
    static let imageNotBuilt: Int32 = 69
    /// The daemon is unavailable (75).
    static let daemonUnavailable: Int32 = 75
}

/// `aviary image build [--agent <id>]`.
///
/// The daemon builds; this command asks for the build, follows its log once a second and
/// exits with its result. A build that is already queued or running is joined. Ctrl-C, a
/// termination signal or a hangup cancels the build and exits 130. A command that dies leaves
/// the build running.
struct ImageBuildCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "build",
        abstract: "Start a build of the project's image and follow its log.")

    @Option(
        name: [.customShort("a"), .long],
        help: ArgumentHelp(
            "The agent whose image is built: \(AgentOption.bundledAgents.joined(separator: " or ")). "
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

        let root = ImageClient.projectRoot(context)
        // The daemon builds a missing base first. Its build is of kind `base`;
        // the second request is then for the project's own image.
        var builtBase = false
        while true {
            let started: BuildStartReply
            do {
                started = try await connection.buildImage(
                    ImageRequest(projectRoot: root, agentId: agent))
            } catch {
                return ImageClient.fail(error, context: context)
            }
            guard let build = started.build else {
                // The project uses the base image that was just built.
                if builtBase { return ExitStatus.valid }
                // Nothing is to build. The daemon says why.
                let reason = started.nothingBuilt ?? "Nothing was built."
                context.writeOutput(SafeText.clean(reason, keepNewlines: false) + "\n")
                return ExitStatus.valid
            }
            let isBase = build.kind == .base
            if isBase {
                context.printError(
                    "The base image of \(agent) is missing, so it is built first.")
            }
            let status = await follow(
                build, joined: started.joined, connection: connection, root: root,
                context: context, services: services)
            guard status == ExitStatus.valid, isBase, !builtBase else { return status }
            builtBase = true
        }
    }

    /// Follows the log of `build` to its end and gives the status of the command.
    private func follow(
        _ build: BuildSummary, joined: Bool, connection: DaemonConnection, root: String,
        context: CLIContext, services: ImageServices
    ) async -> Int32 {
        let id = build.id
        if joined {
            context.printError(
                "A build is already \(build.state.rawValue); following \(ImageText.safe(id)).")
        }

        let interrupted = Mutex(false)
        let signals = services.signals()
        signals.start { signal in
            switch signal {
            case .interrupt, .terminate, .hangUp: interrupted.withLock { $0 = true }
            case .windowChange: break
            }
        }
        defer { signals.stop() }

        // The log flows on standard output, so the loading line is written once, not redrawn.
        let waiting = Waiting(
            "Building the image \(ImageText.safe(id))", context: context, redraws: false)
        defer { waiting.end() }
        do {
            var offset = 0
            var printer = ImageClient.LogPrinter()
            while true {
                if interrupted.withLock({ $0 }) {
                    waiting.end()
                    return await cancel(id, connection: connection, context: context)
                }
                waiting.tick()
                let chunk = try await connection.readBuildLog(id, offset: offset)
                context.writeOutput(printer.feed(chunk.bytes, final: chunk.ended))
                let moved = chunk.nextOffset > offset
                offset = max(offset, chunk.nextOffset)
                if chunk.ended { break }
                // The daemon cuts a piece back to its last line feed, so a piece is rarely
                // full. One that holds more than half the limit means more may wait.
                if moved && ImageClient.readsOn(chunk) { continue }
                await ImageClient.pause(
                    services.pollInterval, until: { interrupted.withLock { $0 } })
            }
            waiting.end()
            return try await result(
                of: build, connection: connection, root: root, context: context)
        } catch {
            waiting.end()
            return ImageClient.failResult(error, context: context)
        }
    }

    /// Sends one `cancelBuild` and gives the status of a stopped command.
    private func cancel(
        _ id: String, connection: DaemonConnection, context: CLIContext
    ) async -> Int32 {
        do {
            let summary = try await connection.cancelBuild(id)
            if summary.keptForRun == true {
                // A run waits for this build, so the cancel did not stop it.
                context.result(.warning, "the build goes on for a run: \(ImageText.safe(id))")
            } else {
                context.result(.warning, "the build \(ImageText.safe(id)) was cancelled.")
            }
        } catch {
            context.result(
                .failure,
                "the build could not be cancelled: "
                    + SafeText.clean("\(error)", keepNewlines: false))
        }
        return ImageClient.stopped
    }

    /// The end of the build: 0 when it succeeded, else 69 with the failing step.
    private func result(
        of started: BuildSummary, connection: DaemonConnection, root: String, context: CLIContext
    ) async throws -> Int32 {
        let id = started.id
        // A base build belongs to no project.
        let builds = try await connection.listBuilds(
            BuildListRequest(
                projectRoot: started.kind == .base ? nil : root, agentId: agent,
                kind: started.kind))
        let shown = ImageText.safe(id)
        guard let build = builds.first(where: { $0.id == id }) else {
            // A build the list no longer shows. The log ended; call it done.
            context.result(.success, "The build \(shown) ended.", toError: true)
            return ExitStatus.valid
        }
        switch build.state {
        case .succeeded:
            context.result(.success, "The build \(shown) succeeded.", toError: true)
            return ExitStatus.valid
        case .queued, .running:
            context.result(.success, "The build \(shown) goes on in the daemon.", toError: true)
            return ExitStatus.valid
        case .failed, .cancelled, .interrupted:
            let step = build.failedStep.map { " at step \"\(ImageText.safe($0))\"" } ?? ""
            context.result(.failure, "the build \(shown) \(build.state.rawValue)\(step)")
            return ImageClient.notBuilt
        }
    }
}
