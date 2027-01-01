import AviaryKit
import Foundation
import Observation

/// The daemon call behind the lock.
public protocol ActionLockClient: Sendable {
    func actionLock(_ request: ActionLockRequest) async throws -> ActionLockState
}

extension LiveDaemonClient: ActionLockClient {
    public func actionLock(_ request: ActionLockRequest) async throws -> ActionLockState {
        try await perform(retry: request.action == .state) { try await $0.actionLock(request) }
    }
}

/// The lock of the window. The daemon keeps it; this shows it, and asks for the password only
/// when it is closed. Every action that needs an administrator gets its leave here.
@MainActor @Observable
public final class ActionLockModel: DeleteAuthorizing {
    /// Nil until the daemon answered.
    public private(set) var state: ActionLockState?
    /// When the lock closes by itself; nil while it is closed.
    public private(set) var closesAt: Date?
    public private(set) var isWorking = false
    public private(set) var error: String?

    /// The times the settings offer.
    public nonisolated static let choices = [0, 1, 5, 15, 60]
    /// An action does not start on a lock that closes before the action can end.
    nonisolated static let leastSeconds = 15

    @ObservationIgnored private let client: (any ActionLockClient)?
    @ObservationIgnored private let authorizer: any DeleteAuthorizing
    @ObservationIgnored private let now: @Sendable () -> Date

    public init(
        client: (any ActionLockClient)?, authorizer: any DeleteAuthorizing,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.authorizer = authorizer
        self.now = now
    }

    public var isOpen: Bool { closesAt != nil }
    /// True when one password is good for one action only, so the lock never stays open.
    public var asksEachTime: Bool { state?.minutes == 0 }

    public static func title(minutes: Int) -> String {
        switch minutes {
        case 0: "Ask every time"
        case 1: "1 minute"
        case 60: "1 hour"
        default: "\(minutes) minutes"
        }
    }

    /// What the person may choose: no more than the policy allows, and always the time in force.
    public var offered: [Int] {
        let most = state?.maximum ?? ActionLockState.range.upperBound
        return Set(Self.choices.filter { $0 <= most } + [state?.minutes].compactMap(\.self))
            .sorted()
    }

    /// The time left as the window writes it: "4:09".
    public func timeLeft(at date: Date) -> String? {
        guard let closesAt else { return nil }
        let left = max(0, Int(closesAt.timeIntervalSince(date).rounded(.up)))
        return "\(left / 60):" + String(format: "%02d", left % 60)
    }

    public func refresh() async {
        guard !isWorking else { return }
        await send(ActionLockRequest(.state), quiet: true)
    }

    /// Opens the closed lock with the system's dialog, or closes the open one.
    public func toggle() async {
        guard client != nil, !isWorking else { return }
        if isOpen { return await lock() }
        isWorking = true
        defer { isWorking = false }
        error = nil
        await withPassword { form in
            await self.send(ActionLockRequest(.unlock, authorization: form))
        }
    }

    public func lock() async {
        closesAt = nil
        await send(ActionLockRequest(.lock))
    }

    /// A longer time asks for the password, unless the lock is open. A shorter one does not.
    public func setMinutes(_ minutes: Int) async {
        guard let state, minutes != state.minutes, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        error = nil
        guard minutes > state.minutes, !hasTime else {
            return await send(ActionLockRequest(.setMinutes, minutes: minutes))
        }
        await withPassword { form in
            await self.send(
                ActionLockRequest(.setMinutes, minutes: minutes, authorization: form))
        }
    }

    /// Leave for an action: at once while the lock is open, else through the system's dialog.
    /// That password opens the lock too, for the time that is set.
    public func authorize() async -> DeleteAuthorizationResult {
        await refresh()
        if hasTime { return .granted(DeleteAuthorizationGrant(form: nil)) }
        return await authorizer.authorize()
    }

    private var hasTime: Bool {
        closesAt.map { $0.timeIntervalSince(now()) >= Double(Self.leastSeconds) } ?? false
    }

    private func withPassword(_ act: (Data?) async -> Void) async {
        switch await authorizer.authorize() {
        case .granted(let grant):
            await act(grant.form)
            grant.close()
        case .cancelled: return
        case .failed(let text): error = text
        }
    }

    private func send(_ request: ActionLockRequest, quiet: Bool = false) async {
        guard let client else { return }
        do {
            show(try await client.actionLock(request))
        } catch {
            if !quiet { self.error = ErrorText.plain(error) }
        }
    }

    private func show(_ state: ActionLockState) {
        if self.state != state { self.state = state }
        guard state.isOpen else {
            if closesAt != nil { closesAt = nil }
            return
        }
        let end = now().addingTimeInterval(Double(state.secondsLeft))
        if closesAt.map({ abs($0.timeIntervalSince(end)) > 1.5 }) ?? true { closesAt = end }
    }
}
