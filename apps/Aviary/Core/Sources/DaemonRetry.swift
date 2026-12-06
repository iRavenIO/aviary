import Foundation

/// What launchd says about the daemon's job (`launchctl print`).
public enum DaemonJobStatus: Sendable, Equatable {
    /// No job with the daemon's label is registered.
    case notLoaded
    /// The job is registered. `runs` is how often launchd started it, when it said so.
    /// `otherProgram` is the daemon of another installed copy of Aviary that the job runs.
    case loaded(runs: Int?, otherProgram: String?)
}

/// When the app stops trying to reach its daemon (owner's review of 6 December 2026). While
/// the job is registered and not exiting again and again, the app keeps trying with a growing
/// pause. It gives up when the job is gone, belongs to another copy, or keeps exiting; after
/// `attemptLimit` failed tries; and at once when the daemon answered but refused or failed the
/// request (review S2). The rule holds no clock: the caller waits the pause it returns.
public struct DaemonRetry: Sendable, Equatable {
    /// The pauses between tries, in seconds; the last one repeats.
    public static let delays: [TimeInterval] = [1, 2, 4, 5]
    /// This many new starts of the job without an answer means it exits again and again.
    public static let restartLimit = 3
    /// The most failed tries in a row before the app gives up: with the pauses above, about
    /// a minute (review S2).
    public static let attemptLimit = 12

    /// Why the app stopped trying.
    public enum Reason: Sendable, Equatable {
        case notRegistered
        case otherCopy(program: String)
        case keepsExiting
        /// `attemptLimit` tries failed.
        case tooManyTries
        /// The daemon answered but refused or failed the request, for example a protocol
        /// version it does not speak or a call that fails after `hello`.
        case refused
    }

    /// What to do after a failed try.
    public enum Verdict: Sendable, Equatable {
        case keepTrying(after: TimeInterval)
        case giveUp(Reason)
    }

    /// Failed tries since the last answer.
    public private(set) var attempt = 0
    /// The job's start count at the first failed try since the last answer.
    private var baselineRuns: Int?
    /// True once the rule gave up, until `reset()`. The caller then stops asking launchd
    /// (review S3).
    public private(set) var gaveUp = false

    public init() {}

    /// A try failed while launchd reports `job`. `refused` is true when the daemon answered
    /// but refused or failed the request: no pause helps then.
    public mutating func failed(job: DaemonJobStatus, refused: Bool = false) -> Verdict {
        let verdict = judge(job: job, refused: refused)
        if case .giveUp = verdict { gaveUp = true }
        return verdict
    }

    private mutating func judge(job: DaemonJobStatus, refused: Bool) -> Verdict {
        if refused { return .giveUp(.refused) }
        switch job {
        case .notLoaded:
            return .giveUp(.notRegistered)
        case .loaded(let runs, let other):
            if let other { return .giveUp(.otherCopy(program: other)) }
            if let runs {
                if let baseline = baselineRuns {
                    if runs - baseline >= Self.restartLimit { return .giveUp(.keepsExiting) }
                } else {
                    baselineRuns = runs
                }
            }
            if attempt >= Self.attemptLimit { return .giveUp(.tooManyTries) }
            let delay = Self.delays[min(attempt, Self.delays.count - 1)]
            attempt += 1
            return .keepTrying(after: delay)
        }
    }

    /// The daemon answered, or the person asked to try again: start over.
    public mutating func reset() {
        self = DaemonRetry()
    }
}
