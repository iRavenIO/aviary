import AviaryKit
import Foundation

/// A change of the lock that the installation log keeps.
public enum ActionLockNote: Sendable, Equatable {
    case opened(minutes: Int)
    case closed(byPerson: Bool)
    case minutes(from: Int, to: Int)
}

/// The one lock before every action that needs an administrator's password. It opens when a
/// form holds the right, for the minutes of `app.unlockMinutes`, and is closed when the daemon
/// starts. Use does not make the time longer. It never sees the password.
public actor ActionLock {
    /// Two clocks since a fixed moment. Neither follows a change of the Mac's date; only `passed`
    /// goes on while the Mac sleeps.
    public struct Time: Sendable {
        public var passed: Duration
        public var awake: Duration

        public init(passed: Duration, awake: Duration) {
            self.passed = passed
            self.awake = awake
        }

        public static func live() -> @Sendable () -> Time {
            let passed = ContinuousClock.now
            let awake = SuspendingClock.now
            return {
                Time(passed: passed.duration(to: .now), awake: awake.duration(to: .now))
            }
        }
    }

    private struct Opening {
        let at: Time
        let minutes: Int
    }

    /// The two clocks are read one after the other, so they never agree exactly.
    static let sleepTolerance = Duration.seconds(1)

    private let checker: any DeleteAuthorizationChecking
    private let minutes: @Sendable () -> Int
    private let time: @Sendable () -> Time
    private let note: @Sendable (ActionLockNote) async throws -> Void
    private var opening: Opening?
    /// Rises with each closing, so an opening that waits for the log does not outlive one.
    private var closings = 0
    /// The form that opened the lock last. It does not open it a second time.
    private var spentForm: Data?

    public init(
        checker: any DeleteAuthorizationChecking = SystemDeleteAuthorization(),
        minutes: @escaping @Sendable () -> Int = { 0 },
        time: @escaping @Sendable () -> Time = Time.live(),
        note: @escaping @Sendable (ActionLockNote) async throws -> Void = { _ in }
    ) {
        self.checker = checker
        self.minutes = minutes
        self.time = time
        self.note = note
    }

    /// True when the action may go on: the form holds the right, or there is no form and the lock
    /// is open. A form that is there and does not hold the right is refused in any case.
    public func admits(_ form: Data?) async -> Bool {
        guard let form else { return await secondsLeft() > 0 }
        guard form.count == ChangeService.authorizationFormLength,
            checker.holdsRight(DeleteRunRequest.adminRight, form: form)
        else { return false }
        await open(with: form)
        return true
    }

    /// Seconds until the lock closes; 0 when it is closed.
    public func secondsLeft() async -> Int {
        guard let opening else { return 0 }
        let now = time()
        let slept = (now.passed - now.awake) - (opening.at.passed - opening.at.awake)
        if slept > Self.sleepTolerance {
            await close(byPerson: false)
            return 0
        }
        let length = Duration.seconds(60 * min(opening.minutes, minutes()))
        let left = length - (now.passed - opening.at.passed)
        guard left > .zero else {
            self.opening = nil
            return 0
        }
        return Int(left.components.seconds) + (left.components.attoseconds > 0 ? 1 : 0)
    }

    public func close(byPerson: Bool) async {
        closings += 1
        guard opening != nil else { return }
        opening = nil
        try? await note(.closed(byPerson: byPerson))
    }

    /// An opening that the log does not keep does not happen; the action itself goes on.
    private func open(with form: Data) async {
        let length = minutes()
        guard length > 0, form != spentForm, await secondsLeft() == 0 else { return }
        spentForm = form
        let before = closings
        let at = time()
        do { try await note(.opened(minutes: length)) } catch { return }
        guard closings == before else { return }
        opening = Opening(at: at, minutes: length)
    }
}
