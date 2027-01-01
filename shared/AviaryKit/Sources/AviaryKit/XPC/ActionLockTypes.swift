import Foundation

/// What a call of `actionLock` asks for. Protocol 66.
public enum ActionLockAction: String, Codable, Sendable {
    case state
    /// Opens the lock. Needs an administrator's authorisation.
    case unlock
    case lock
    /// Sets how long one password is good. A longer time needs the password, a shorter one not.
    case setMinutes
}

/// `actionLock(ActionLockRequest) -> ActionLockState`. Protocol 66.
public struct ActionLockRequest: Codable, Sendable, Equatable {
    public var action: ActionLockAction
    /// Only for `setMinutes`.
    public var minutes: Int?
    /// The external form of an authorisation that holds `DeleteRunRequest.adminRight`.
    public var authorization: Data?

    public init(_ action: ActionLockAction, minutes: Int? = nil, authorization: Data? = nil) {
        self.action = action
        self.minutes = minutes
        self.authorization = authorization
    }
}

/// The lock as it stands. While it is open, an action that needs the password goes on without.
public struct ActionLockState: Codable, Sendable, Equatable {
    /// The key `app.unlockMinutes`.
    public static let range = 0...60
    public static let defaultMinutes = 5

    /// Seconds until the lock closes by itself; 0 when it is closed.
    public var secondsLeft: Int
    /// How long one password is good. 0 asks for each action.
    public var minutes: Int
    /// The most minutes the policy allows; nil when it sets no limit.
    public var maximum: Int?
    /// True when the policy sets the minutes and nobody can change them here.
    public var isManaged: Bool

    public var isOpen: Bool { secondsLeft > 0 }

    public init(
        secondsLeft: Int, minutes: Int, maximum: Int? = nil, isManaged: Bool = false
    ) {
        self.secondsLeft = secondsLeft
        self.minutes = minutes
        self.maximum = maximum
        self.isManaged = isManaged
    }
}
