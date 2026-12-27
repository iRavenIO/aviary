import AviaryConfig
import AviaryKit
import AviaryTelemetry
import Foundation

/// The clock of `run.maxMinutes`. It calls `reached` once when the run has
/// lasted its minutes; the run then ends as a Stop ends it.
///
/// Time on standby or paused counts too, and time while the Mac sleeps does not,
/// since the daemon's clock stands still then.
final class RunTimeLimit: Sendable {
    /// The limit of a `task` run when no file and no policy sets one.
    static let taskMinutes = 120

    /// The member of `runs.stats` that says the run reached its limit, with its minutes.
    static let member = "timeLimit"

    /// The clock of a real run. It stands still while the Mac sleeps.
    static let macClock: any TelemetryClock = SuspendingTelemetryClock()

    private let task: Task<Void, Never>

    init(minutes: Int, clock: any TelemetryClock, reached: @escaping @Sendable () -> Void) {
        let end = clock.now() + .seconds(minutes * 60)
        task = Task {
            while !Task.isCancelled {
                let left = end - clock.now()
                guard left > .zero else { return reached() }
                do { try await clock.sleep(for: left) } catch { return }
            }
        }
    }

    deinit { task.cancel() }

    func end() { task.cancel() }

    /// The limit of a run whose configuration says `configured`.
    static func minutes(_ configured: Int?, isTask: Bool) -> Int? {
        configured ?? (isTask ? taskMinutes : nil)
    }

    /// The limit of a run for which no file sets one, under a policy that allows only some values.
    /// No limit at all, or a task's 120 minutes, would pass the policy, so the
    /// longest value it allows holds. Nil when the policy names no longest value.
    static func policyMinutes(_ policy: PolicyDocument?, isTask: Bool) -> Int? {
        guard let rule = policy?.allowRule(for: KeyPath(keys: "run", "maxMinutes")) else {
            return nil
        }
        let most: Int? =
            switch rule.form {
            case .range(_, let max): max.flatMap { Int(exactly: $0.rounded(.down)) }
            case .values(let values): values.compactMap(\.int).max()
            case .patterns: nil
            }
        guard let most, most >= 1 else { return nil }
        return isTask ? min(most, taskMinutes) : most
    }

    /// The limit the run reached, or nil when something else ended it.
    static func reached(_ run: Run) -> Int? {
        guard case .object(let stats)? = run.stats, case .int(let minutes)? = stats[member]
        else { return nil }
        return Int(exactly: minutes)
    }

    static func reason(_ minutes: Int) -> String {
        "it reached its time limit of \(minutes) \(minutes == 1 ? "minute" : "minutes")"
    }
}
