import AviaryKit
import AviaryStorage
import Foundation

/// How a run ended, when the store did not take it. The
/// daemon keeps it until it ends itself; the next start then marks a run that still reads as live
/// as Interrupted.
public struct UnwrittenRunEnd: Sendable {
    var state: RunState
    var endedAt: EpochMicroseconds
    var exitCode: Int?
    var failureReason: String?
    var task: RunTaskEnd?
    /// Who ended the run; nil when its program did.
    var actor: EventActor?
    var reason: RunEndReason?

    public init(
        state: RunState, endedAt: EpochMicroseconds, exitCode: Int?, failureReason: String?,
        task: RunTaskEnd?, actor: EventActor? = nil, reason: RunEndReason? = nil
    ) {
        self.reason = reason
        self.actor = actor
        self.state = state
        self.endedAt = endedAt
        self.exitCode = exitCode
        self.failureReason = failureReason
        self.task = task
    }

    /// `run` as its row would read with this end.
    public func apply(to run: Run) -> Run {
        var run = run
        run.state = state
        run.endedAt = endedAt
        run.exitCode = exitCode ?? run.exitCode
        var members: [String: RecordJSON] = [:]
        if case .object(let old)? = run.stats { members = old }
        if let failureReason { members["failureReason"] = .string(failureReason) }
        if let reason { members[HeadlessResult.reasonMember] = .string(reason.rawValue) }
        if let task, let result = try? HeadlessResult.record(task.result) {
            members[HeadlessResult.member] = result
        }
        run.stats = .object(members)
        return run
    }
}
