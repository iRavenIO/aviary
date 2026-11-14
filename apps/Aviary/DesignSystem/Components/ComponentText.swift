import Foundation

// Pure helpers behind the components of spec 4.6: the word, symbol and spoken text for each
// state, so `swift test` can check them without rendering a view. Words come from the
// tables of 4.3. No string here may say "Secure" (UX-8: no generic safe or unsafe badge).

public enum ComponentText {
    // MARK: Status square and pill (run states)

    /// Text beside the status square: the state word, plus the queue reason for Queued.
    public static func stateText(_ state: RunState, queueReason: QueueReason? = nil) -> String {
        if state == .queued, let queueReason {
            return "\(state.word) · \(queueReason.rawValue)"
        }
        return state.word
    }

    /// What VoiceOver reads for a status square or pill.
    public static func stateSpoken(_ state: RunState, queueReason: QueueReason? = nil) -> String {
        if state == .queued, let queueReason {
            return "\(state.word), waiting for \(queueReason.rawValue)"
        }
        return state.word
    }

    // MARK: Type badge

    /// The uppercase word on a timeline type badge.
    public static func badgeText(_ type: TimelineType) -> String { type.word }

    /// "Tool event", "Assistant event".
    public static func badgeSpoken(_ word: String) -> String {
        "\(word.prefix(1).uppercased())\(word.dropFirst().lowercased()) event"
    }

    // MARK: Change status chip

    public static func changeText(
        _ status: ChangeStatus, toReview: Int = 0, applied: Int = 0, automatically: Bool = false
    ) -> String {
        status.chipText(toReview: toReview, applied: applied, automatically: automatically)
    }

    public static func changeSpoken(
        _ status: ChangeStatus, toReview: Int = 0, applied: Int = 0, automatically: Bool = false
    ) -> String {
        "Change status: "
            + changeText(
                status, toReview: toReview, applied: applied, automatically: automatically)
    }

    // MARK: Origin badge

    public static func originText(_ origin: ConfigOrigin) -> String { origin.word }

    public static func originSpoken(_ origin: ConfigOrigin) -> String {
        "Value from \(origin.spokenName)"
    }

    // MARK: Profile label

    public static func profileText(_ profile: ProfileName) -> String { profile.word }

    public static func profileSpoken(_ profile: ProfileName) -> String {
        "Security profile: \(profile.word)"
    }

    // MARK: Key and value table

    public static func rowSpoken(key: String, value: String) -> String { "\(key): \(value)" }
}

/// Where an effective value came from (4.6 Origin badge).
public enum ConfigOrigin: String, Sendable, CaseIterable {
    case defaults, global, agent, project, run

    /// The badge word.
    public var word: String {
        switch self {
        case .defaults: "DEFAULT"
        case .global: "GLOBAL"
        case .agent: "AGENT"
        case .project: "PROJECT"
        case .run: "RUN"
        }
    }

    public var spokenName: String {
        switch self {
        case .defaults: "Default"
        case .global: "Global"
        case .agent: "Agent"
        case .project: "Project"
        case .run: "Run"
        }
    }
}

/// The profile name shown before the posture strip (4.6, 7.3).
public enum ProfileName: String, Sendable, CaseIterable {
    case strict, openNetwork, direct, fullAccess, custom

    public var word: String {
        switch self {
        case .strict: "Strict"
        case .openNetwork: "Open network"
        case .direct: "Direct"
        case .fullAccess: "Full access"
        case .custom: "Custom"
        }
    }

    /// The name only while all four dimensions match a profile row of 7.3; any other mix is
    /// Custom.
    public static func matching(_ dimensions: ProfileDimensions) -> ProfileName {
        switch (
            dimensions.files, dimensions.network, dimensions.guestUser, dimensions.changes
        ) {
        case (.isolated, .allowlist, .agent, .manual): .strict
        case (.isolated, .open, .agent, .manual): .openNetwork
        case (.direct, .open, .agent, .notApplicable): .direct
        case (.direct, .open, .root, .notApplicable): .fullAccess
        default: .custom
        }
    }
}

/// The four dimensions of 7.3.
public struct ProfileDimensions: Sendable, Hashable {
    public enum Files: Sendable { case isolated, direct }
    public enum Network: Sendable { case allowlist, open }
    public enum GuestUser: Sendable { case agent, root, declared }
    public enum Changes: Sendable { case manual, automatic, notApplicable }

    public var files: Files
    public var network: Network
    public var guestUser: GuestUser
    public var changes: Changes

    public init(files: Files, network: Network, guestUser: GuestUser, changes: Changes) {
        self.files = files
        self.network = network
        self.guestUser = guestUser
        self.changes = changes
    }
}
