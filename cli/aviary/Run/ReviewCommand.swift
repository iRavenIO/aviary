import ArgumentParser
import AviaryKit
import Foundation

/// What `aviary review` needs from outside: the daemon and a way to open a URL. Tests inject a
/// fake daemon and an opener that records the URL, so no test opens a real URL.
struct ReviewServices: Sendable {
    var launcher: DaemonLauncher
    /// Asks the system to open the URL. True when an application took it.
    var open: @Sendable (URL) async -> Bool

    static func live(context: CLIContext) -> ReviewServices {
        ReviewServices(
            launcher: .live(
                environment: context.environment, homeDirectory: context.homeDirectory,
                currentDirectory: context.currentDirectory),
            open: { url in await ReviewURL.openWithSystem(url) })
    }
}

/// The URL that asks the Aviary app to open the Review window of a run (ruling H28).
enum ReviewURL {
    static let scheme = "aviary"
    static let host = "review"

    /// `aviary://review/<run-id>`. The id is one path segment: anything outside the unreserved
    /// characters is percent-encoded, so an id can never add a segment or a query.
    static func make(runId: String) -> URL? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let segment = runId.addingPercentEncoding(withAllowedCharacters: allowed),
            !segment.isEmpty
        else { return nil }
        return URL(string: "\(scheme)://\(host)/\(segment)")
    }

    /// Opens `url` with `/usr/bin/open`. A status other than 0 means no application handles it.
    static func openWithSystem(_ url: URL) async -> Bool {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = [url.absoluteString]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                return process.terminationStatus == 0
            } catch {
                return false
            }
        }.value
    }
}

/// `aviary review <run-id>` (spec 14.2, ruling H28): print one line with the counts and ask the
/// app to open the Review window. It applies nothing from the terminal. With no run, or with
/// `--list`, it lists the finished runs that have changes (premium plan, task C6).
struct ReviewCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "review",
        abstract: "Open the Review window of a run, or list the runs with changes.")

    @Argument(
        help: ArgumentHelp("The id of the run, as `aviary ps` shows it.", valueName: "run"),
        completion: .runIds)
    var runId: String?

    @Flag(help: "List the finished runs that have changes, newest first.")
    var list = false

    @Option(
        name: .customLong("take-mac"),
        help: ArgumentHelp(
            "Take the Mac's version of one file that changed on both sides.", valueName: "path"))
    var takeMac: String?

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    /// The counts line: "5 files changed: 2 added, 1 modified, 1 deleted; 2 need attention."
    static func summaryLine(_ summary: ChangeSetSummary) -> String {
        let stats = summary.changeSet.stats
        let total = stats?.total ?? summary.total
        var text = total == 1 ? "1 file changed" : "\(total) files changed"
        var parts: [String] = []
        if let stats {
            let kinds: [(Int, String)] = [
                (stats.added, "added"), (stats.modified, "modified"),
                (stats.deleted, "deleted"), (stats.renamed, "renamed"),
                (stats.modeChanged, "mode changed"), (stats.typeChanged, "type changed"),
            ]
            parts = kinds.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        }
        if !parts.isEmpty { text += ": " + parts.joined(separator: ", ") }
        if let flagged = stats?.flagged, flagged > 0 { text += "; \(flagged) need attention" }
        return text + "."
    }

    func perform(in context: CLIContext, services: ReviewServices) async -> Int32 {
        guard let runId, !list else {
            if runId != nil {
                context.printError("aviary: --list takes no run id")
                return ExitStatus.usage
            }
            if takeMac != nil {
                context.printError("aviary: --take-mac needs a run id")
                return ExitStatus.usage
            }
            return await Self.performList(in: context, launcher: services.launcher)
        }
        guard StopCommand.isPlausible(runId), let url = ReviewURL.make(runId: runId) else {
            context.printError("aviary: that is not a run id")
            return ExitStatus.usage
        }
        let connection: DaemonConnection
        switch await services.launcher.connect() {
        case .success(let made): connection = made
        case .failure(let failure):
            context.printError(
                RunText.prefix + "the Aviary daemon is not available: "
                    + SafeText.clean(failure.reason, keepNewlines: false))
            return RunExit.unavailable
        }
        defer { connection.close() }
        if let takeMac { return await Self.take(takeMac, runId: runId, connection, context) }
        let sets: [ChangeSetSummary]
        do {
            sets = try await connection.changeSets(runId: runId)
        } catch let error as AviaryError {
            context.printError(RunText.prefix + SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        } catch {
            context.printError(RunText.prefix + "the changes could not be read.")
            return ExitStatus.failure
        }
        let id = SafeText.clean(runId, keepNewlines: false)
        // A run has at most one change set (ruling H2); the last one stands.
        guard let summary = sets.last else {
            context.print("Run \(id) has no changes to review.")
            await Self.printSync(runId: runId, connection, context)
            return ExitStatus.valid
        }
        var line = "Run \(id): " + Self.summaryLine(summary)
        if let warning = summary.warning {
            line += " " + SafeText.clean(warning, keepNewlines: false)
        }
        context.print(line)
        await Self.printSync(runId: runId, connection, context)
        if await services.open(url) {
            context.print("Review open in Aviary.")
        } else {
            // Spec is silent: with no app to take the URL the command ends with status 0.
            context.print(
                "The Aviary app did not open. Open Aviary and choose run \(id) in Runs to review "
                    + "these changes.")
        }
        return ExitStatus.valid
    }
}
