import AviaryKit
import Foundation
import Observation

/// What the Memory tab needs of the daemon: the run's saved memory files (protocol 47).
public protocol RunMemoryClient: Sendable {
    func runMemory(_ runId: String) async throws -> RunMemoryReply
}

extension LiveDaemonClient: RunMemoryClient {
    public func runMemory(_ runId: String) async throws -> RunMemoryReply {
        // A live read asks the guest for each file, as "Files of the agent" does.
        try await perform(limit: Self.contextLimit, retry: false) { try await $0.runMemory(runId) }
    }
}

/// The words of the memory files on the Memory tab. Plain text.
public enum RunMemoryText {
    public static let empty = "No memory is saved for this agent yet."
    public static let unreadable = "The saved memory could not be read."
    public static let cut = "Shown in part: the file is longer."
    /// Above the files of a running run.
    public static let liveLine = "Read from the running VM. Saved on your Mac when the run ends."
    /// The empty line of a running run (nothing written yet).
    public static let emptyLive =
        "The agent has not written any memory yet. Files it saves in the VM show here."
    /// The empty line of a run that never started.
    public static let neverStarted = "This run never started, so it has no memory."

    /// "Written in this run", or "Saved by run 4 of 5".
    public static func sourceLine(_ source: RunMemorySource) -> String {
        switch source.kind {
        case .thisRun: "Written in this run"
        case .earlierRun: "Saved by run \(source.runNumber) of \(source.runCount)"
        }
    }
}

/// The memory files of one run, read once from the daemon. Read only.
@MainActor @Observable
public final class RunMemoryModel {
    public enum Phase: Equatable { case idle, loading, loaded, failed }

    public private(set) var phase: Phase = .idle
    public private(set) var reply: RunMemoryReply = .empty
    @ObservationIgnored private var requestCounter = 0
    @ObservationIgnored private let runId: String
    @ObservationIgnored private let client: (any RunMemoryClient)?

    public init(runId: String, client: (any RunMemoryClient)?) {
        self.runId = runId
        self.client = client
    }

    /// For a render: a model that already holds a reply.
    public init(runId: String, reply: RunMemoryReply) {
        self.runId = runId
        self.client = nil
        self.reply = reply
        self.phase = .loaded
    }

    public var files: [RunMemoryFile] { reply.files }
    /// True when the files were read from the running VM.
    public var isLive: Bool { reply.live == true }
    public var sourceLine: String? {
        isLive ? RunMemoryText.liveLine : reply.source.map(RunMemoryText.sourceLine)
    }

    public func load() async {
        guard phase == .idle else { return }
        await refresh()
    }

    /// Reads the memory again: when the tab opens and on the Refresh button. Files already
    /// shown stay until the new answer comes.
    public func refresh() async {
        guard let client, phase != .loading else { return }
        // A newer refresh wins; an older answer that lands later is dropped.
        requestCounter += 1
        let mine = requestCounter
        let before = phase
        if before == .idle { phase = .loading }
        do {
            let answer = try await client.runMemory(runId)
            guard mine == requestCounter else { return }
            reply = answer
            phase = .loaded
        } catch {
            guard mine == requestCounter else { return }
            phase = before == .loaded ? .loaded : .failed
        }
    }
}
