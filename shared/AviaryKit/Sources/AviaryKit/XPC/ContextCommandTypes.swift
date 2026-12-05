import Foundation

// Protocol 20 (amendment C47, ruling X9 of `context-plan.md`): a client asks the daemon to type
// the agent's own compact or clear command into the agent's terminal.

/// The command `typeContextCommand` types. A closed list: the daemon types the command the
/// bundled agent definition names for it, never text from the request.
public enum ContextCommand: String, Codable, Sendable, Equatable, CaseIterable {
    /// The agent's compact command, such as `/compact`.
    case compact
    /// The agent's clear command, such as `/clear`.
    case clear
}

/// `typeContextCommand(TypeContextCommandRequest) -> TypeContextCommandReply`. The command is
/// a closed list, so any other value does not decode and is refused.
public struct TypeContextCommandRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var command: ContextCommand

    public init(runId: String, command: ContextCommand) {
        self.runId = runId
        self.command = command
    }
}

/// The reply of `typeContextCommand`.
public struct TypeContextCommandReply: Codable, Sendable, Equatable {
    /// True when the daemon typed the command.
    public var typed: Bool
    /// Why it did not type, in plain words, when `typed` is false: the run is not Running, a
    /// turn is open, or typed input waits unsent in the terminal.
    public var reason: String?

    public init(typed: Bool, reason: String? = nil) {
        self.typed = typed
        self.reason = reason
    }
}
