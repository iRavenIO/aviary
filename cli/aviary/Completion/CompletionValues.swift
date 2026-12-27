import ArgumentParser
import AviaryKit
import Foundation
import Synchronization

/// Where the live values of shell completion come from. The
/// daemon parts are injected, so tests use the fake daemon and never the real one.
struct CompletionSource: Sendable {
    /// The ids of the active runs, as `aviary ps` lists them.
    var runIds: @Sendable () async -> [String]
    /// The ids of the project's image builds, for `aviary image logs`.
    var buildIds: @Sendable () async -> [String]
    /// The tags of the project's golden images, for `--image-tag` and `aviary image golden`.
    var imageTags: @Sendable () async -> [String] = { [] }
    /// The ids of the project's golden images, for `aviary image golden`.
    var goldenImageIds: @Sendable () async -> [String] = { [] }

    /// The source of this process: the daemon of `context`, asked once and never started.
    static func live(context: CLIContext) -> CompletionSource {
        daemon(
            .live(
                environment: context.environment, homeDirectory: context.homeDirectory,
                currentDirectory: context.currentDirectory),
            context: context)
    }

    /// Asks the daemon `launcher` reaches. The launcher tries once: it never opens the app and
    /// never waits, so a daemon that is not running gives no values at once.
    ///
    /// Spec is silent on how long a completion may wait for its answer; 2 seconds, as one `hello`
    /// try. Tests give more, so a loaded Mac does not decide what they see.
    static func daemon(
        _ launcher: DaemonLauncher, context: CLIContext, answerWait: TimeInterval = 2
    ) -> CompletionSource {
        var quiet = launcher
        quiet.mode = .retryOnly
        quiet.wait = 0
        let once = quiet
        let projectRoot = ImageClient.projectRoot(context)
        return CompletionSource(
            runIds: {
                await ask(once, answerWait) { connection in
                    let live: [RunState] = [.queued, .starting, .running, .paused]
                    return try await connection.listRuns(RunListRequest(states: live)).map(\.id)
                }
            },
            buildIds: {
                await ask(once, answerWait) { connection in
                    try await connection.listBuilds(
                        BuildListRequest(
                            projectRoot: projectRoot, agentId: AgentOption.firstVersionAgent,
                            kind: .project)
                    ).map(\.id)
                }
            },
            imageTags: {
                await ask(once, answerWait) { connection in
                    try await goldenImages(connection, projectRoot).compactMap(\.tag?.rawValue)
                }
            },
            goldenImageIds: {
                await ask(once, answerWait) { connection in
                    try await goldenImages(connection, projectRoot).map(\.id.rawValue)
                }
            })
    }

    /// The golden images of the project at `projectRoot`, of every agent.
    private static func goldenImages(
        _ connection: DaemonConnection, _ projectRoot: String
    ) async throws -> [CustomImageSummary] {
        try await connection.listCustomImages(ListCustomImagesRequest(projectRoot: projectRoot))
    }

    /// The answer of `call`, or nothing when the daemon cannot be reached or the call fails.
    private static func ask(
        _ launcher: DaemonLauncher, _ wait: TimeInterval,
        _ call: @escaping @Sendable (DaemonConnection) async throws -> [String]
    ) async -> [String] {
        guard case .success(let connection) = await launcher.connect() else { return [] }
        defer { connection.close() }
        return
            (try? await DaemonCall.within(wait, closing: connection) { try await call(connection) })
            ?? []
    }
}

/// The live values of shell completion and the answer to the parser's `---completion` call.
enum CompletionValues {
    /// What a completion asks for.
    enum Kind: Sendable {
        case runIds, buildIds, settingKeys, agentIds, imageTags, goldenImageIds
    }

    /// The most values one completion gives.
    static let limit = 200

    /// The source and context of the completion call in progress.
    private struct Current: Sendable {
        var source: CompletionSource
        var context: CLIContext
    }

    private static let current = Mutex<Current?>(nil)
    /// One completion call at a time in this process: the parser's closures are static, so the
    /// source they read is held here for the length of one call.
    private static let gate = NSLock()

    /// Whether `arguments` are the parser's completion call.
    static func isCompletionCall(_ arguments: [String]) -> Bool {
        arguments.first == "---completion"
    }

    /// Answers a completion call: the values on standard output, status 0. A failure of any
    /// kind prints nothing and is still status 0, so the shell shows no noise.
    static func answer(
        _ arguments: [String], context: CLIContext, source: CompletionSource
    ) async -> Int32 {
        // The parser calls the closures synchronously; they wait for the daemon on a thread of
        // their own, never on a thread of the concurrency pool.
        let text: String = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                gate.lock()
                current.withLock { $0 = Current(source: source, context: context) }
                var text = ""
                do {
                    _ = try AviaryCommand.parseAsRoot(arguments)
                } catch {
                    if AviaryCommand.exitCode(for: error) == .success {
                        text = AviaryCommand.fullMessage(for: error)
                    }
                }
                current.withLock { $0 = nil }
                gate.unlock()
                continuation.resume(returning: text)
            }
        }
        if !text.isEmpty { context.print(text) }
        return ExitStatus.valid
    }

    /// The values of `kind` that start with `prefix`, filtered and capped. Called by the
    /// parser's closures during `answer`; outside it there is no source and no value.
    static func complete(_ kind: Kind, prefix: String) -> [String] {
        guard let now = current.withLock({ $0 }) else { return [] }
        let values: [String]
        switch kind {
        case .settingKeys:
            values = RunSettingKey.allCases.map { key in
                key.rawValue.hasPrefix("run.") ? String(key.rawValue.dropFirst(4)) : key.rawValue
            }
        case .agentIds:
            values = AgentCatalog.listed(now.context)
        case .runIds:
            values = wait(now.source.runIds)
        case .buildIds:
            values = wait(now.source.buildIds)
        case .imageTags:
            values = wait(now.source.imageTags)
        case .goldenImageIds:
            values = wait(now.source.goldenImageIds)
        }
        return filter(values.filter { $0.hasPrefix(prefix) })
    }

    /// The values a shell may be given. Values come from the daemon and are not trusted: a value
    /// with anything outside `[A-Za-z0-9._:/@+-]` (a control character, whitespace, a shell
    /// meta character), an empty value and a value that starts with `-` are dropped. At most
    /// `limit` values are kept.
    static func filter(_ values: [String]) -> [String] {
        var kept: [String] = []
        var seen = Set<String>()
        for value in values where isSafe(value) && !seen.contains(value) {
            seen.insert(value)
            kept.append(value)
            if kept.count == limit { break }
        }
        return kept
    }

    static func isSafe(_ value: String) -> Bool {
        guard !value.isEmpty, !value.hasPrefix("-") else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "A"..."Z", "a"..."z", "0"..."9", ".", "_", ":", "/", "@", "+", "-": return true
            default: return false
            }
        }
    }

    /// The result of `call`, waited for on this thread, which is not one of the pool's.
    private static func wait(_ call: @escaping @Sendable () async -> [String]) -> [String] {
        let box = Mutex<[String]>([])
        let done = DispatchSemaphore(value: 0)
        Task {
            let values = await call()
            box.withLock { $0 = values }
            done.signal()
        }
        done.wait()
        return box.withLock { $0 }
    }
}

extension CompletionKind {
    /// The ids of the active runs.
    static var runIds: CompletionKind {
        .custom { _, _, prefix in CompletionValues.complete(.runIds, prefix: prefix) }
    }

    /// The ids of the project's image builds.
    static var buildIds: CompletionKind {
        .custom { _, _, prefix in CompletionValues.complete(.buildIds, prefix: prefix) }
    }

    /// The keys `aviary settings set` and `unset` take, in their short form.
    static var settingKeys: CompletionKind {
        .custom { _, _, prefix in CompletionValues.complete(.settingKeys, prefix: prefix) }
    }

    /// The agent ids of the definition files.
    static var agentIds: CompletionKind {
        .custom { _, _, prefix in CompletionValues.complete(.agentIds, prefix: prefix) }
    }

    /// The tags of the project's golden images.
    static var imageTags: CompletionKind {
        .custom { _, _, prefix in CompletionValues.complete(.imageTags, prefix: prefix) }
    }

    /// The ids of the project's golden images, and for `edit` their tags too.
    static var goldenImageIds: CompletionKind {
        .custom { _, _, prefix in CompletionValues.complete(.goldenImageIds, prefix: prefix) }
    }

    /// What `aviary image golden edit` takes: a golden image's tag or id.
    static var goldenImageTagsAndIds: CompletionKind {
        .custom { _, _, prefix in
            CompletionValues.filter(
                CompletionValues.complete(.imageTags, prefix: prefix)
                    + CompletionValues.complete(.goldenImageIds, prefix: prefix))
        }
    }
}
