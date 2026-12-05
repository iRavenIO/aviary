import AviaryKit
import Foundation
import Observation

/// The tone of the one line that says how an action ended (premium plan ruling G9): it went
/// well, it failed, or there is only something to note. The view maps it to its result line.
public enum ActionTone: String, Sendable, Equatable, CaseIterable {
    case success, failure, notice
}

/// A delete that failed, with the text the page shows. The Settings page throws it when the
/// app model's delete returns false, carrying the model's own error text.
public struct ClearRunsFailure: Error, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// "Delete all ended runs" on the Settings page (ruling H6). It sends the existing delete call
/// for each ended run, one after another; an active run is never sent. A failure does not stop
/// the rest. The delete and the refresh are closures, so tests use fakes and delete nothing.
@MainActor @Observable
public final class ClearRunsModel {
    /// What the card shows.
    public enum Phase: Equatable {
        case idle
        case working(done: Int, total: Int)
        case finished(deleted: Int, failed: Int, firstError: String?)
    }

    public private(set) var phase: Phase = .idle

    @ObservationIgnored private let delete: @MainActor (String) async throws -> Void
    @ObservationIgnored private let refresh: @MainActor () async -> Void

    public init(
        delete: @escaping @MainActor (String) async throws -> Void,
        refresh: @escaping @MainActor () async -> Void = {}
    ) {
        self.delete = delete
        self.refresh = refresh
    }

    public var isWorking: Bool {
        if case .working = phase { return true }
        return false
    }

    /// The runs the button deletes: every run that is not active.
    public static func endedRuns(_ runs: [RunSummary]) -> [RunSummary] {
        runs.filter { !Formatting.isActive($0.state) }
    }

    /// The space the ended runs use, from each run's stored size. A run with no stored size
    /// counts as unmeasured.
    public static func space(_ runs: [RunSummary]) -> (bytes: Int64, unmeasured: Int) {
        let ended = endedRuns(runs)
        let bytes = ended.compactMap(\.diskBytes).reduce(0, +)
        return (bytes, ended.filter { $0.diskBytes == nil }.count)
    }

    /// The card's line on the ended runs.
    public static func summary(_ runs: [RunSummary]) -> String {
        let count = endedRuns(runs).count
        guard count > 0 else { return "No ended runs." }
        let (bytes, unmeasured) = space(runs)
        let size = Formatting.byteSize(bytes)
        if unmeasured == count {
            return "\(runsText(count)), size not measured yet."
        }
        if unmeasured > 0 {
            return "\(runsText(count)) use at least \(size). \(unmeasured) not measured yet."
        }
        return "\(runsText(count)) use \(size)."
    }

    /// The confirmation's title.
    public static func confirmTitle(_ count: Int) -> String {
        "Delete \(runsText(count))?"
    }

    /// The confirmation's text: what goes with each run, and that it cannot be undone.
    public static func confirmMessage(_ count: Int) -> String {
        let each = count == 1 ? "The run's" : "Each run's"
        return "\(each) record, its changes not yet applied and its checkpoints are deleted. "
            + "Active runs are left. This cannot be undone."
    }

    /// The line the card shows while working or when done; nil when idle.
    public var statusText: String? {
        switch phase {
        case .idle:
            return nil
        case .working(let done, let total):
            return "Deleting \(min(done + 1, total)) of \(total)"
        case .finished(let deleted, let failed, let firstError):
            var text = "Deleted \(Self.runsText(deleted))."
            if failed > 0 {
                text += " \(failed) failed"
                if let firstError { text += ": \(firstError)" }
                if !text.hasSuffix(".") { text += "." }
            }
            return text
        }
    }

    /// The tone of `statusText` once the work ended; nil while idle or working. Any failed
    /// delete makes it a failure; nothing deleted and nothing failed is only a notice.
    public var resultTone: ActionTone? {
        guard case .finished(let deleted, let failed, _) = phase else { return nil }
        if failed > 0 { return .failure }
        return deleted > 0 ? .success : .notice
    }

    /// Deletes every ended run of `runs`, one after another, then refreshes the list. A call
    /// while one is working does nothing; a list with no ended run does nothing.
    public func clear(_ runs: [RunSummary]) async {
        guard !isWorking else { return }
        let ids = Self.endedRuns(runs).map(\.id)
        guard !ids.isEmpty else { return }
        var deleted = 0
        var failed = 0
        var firstError: String?
        phase = .working(done: 0, total: ids.count)
        for (index, id) in ids.enumerated() {
            phase = .working(done: index, total: ids.count)
            do {
                try await delete(id)
                deleted += 1
            } catch {
                failed += 1
                if firstError == nil { firstError = Self.describe(error) }
            }
        }
        await refresh()
        phase = .finished(deleted: deleted, failed: failed, firstError: firstError)
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? ClearRunsFailure { return failure.message }
        return AppModel.describe(error)
    }

    private static func runsText(_ count: Int) -> String {
        count == 1 ? "1 ended run" : "\(count) ended runs"
    }
}
