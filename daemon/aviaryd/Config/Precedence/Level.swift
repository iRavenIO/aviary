import AviaryKit

/// One level of the precedence fold, in its fixed order, later winning.
///
/// All six levels are kept in the type so the data model does not assume the first
/// version's scope. Version 1 feeds four of them: defaults, Global, Project and Run. A policy adds two more: its `defaults` right
/// after the built-in defaults, and its `force` after the run.
public enum ConfigLevel: String, Sendable, Hashable, CaseIterable, Codable, Comparable {
    /// 1. Built-in defaults: the Strict profile and the defaults.
    case `default`
    /// The policy's `defaults`: they replace the built-in defaults; every later level may
    /// change them within the policy's `allow`.
    case policyDefault
    /// 2. Global: `run` in the Global file.
    case global
    /// 3. Agent: `run` in the agent's file.
    case agent
    /// 4. Project: `run` (and `image`) in the project's file.
    case project
    /// 5. Project, for this agent: `agents.<agent-id>.run` in the project's file.
    case projectAgent
    /// 6. Run: run flags or the New Run sheet.
    case run
    /// The policy's `force`: values no level may change.
    case policy

    /// The levels version 1 feeds, in fold order.
    public static let firstVersion: [ConfigLevel] = [.default, .global, .project, .run]

    /// The 1-based position in the fold order: the six levels with the two policy
    /// levels in their places.
    public var rank: Int {
        switch self {
        case .default: return 1
        case .policyDefault: return 2
        case .global: return 3
        case .agent: return 4
        case .project: return 5
        case .projectAgent: return 6
        case .run: return 7
        case .policy: return 8
        }
    }

    /// Fold order: a level compares below every level that overrides it.
    public static func < (lhs: ConfigLevel, rhs: ConfigLevel) -> Bool { lhs.rank < rhs.rank }

    /// The column of the key table that says whether this level may set a key, or
    /// `nil` for the built-in defaults, which may set every key, and for the two policy levels,
    /// whose keys the policy's own checks limit to class `policy`. The key table
    /// counts `agents.<id>.run` under P.
    public var keyTableLevel: ConfigKeyInfo.Level? {
        switch self {
        case .default, .policyDefault, .policy: return nil
        case .global: return .global
        case .agent: return .agent
        case .project, .projectAgent: return .project
        case .run: return .run
        }
    }

    /// The origin badge text (DEFAULT, GLOBAL, AGENT, PROJECT, RUN), and POLICY for
    /// both policy levels. Level 5 is written in the project's file, so it shows
    /// PROJECT.
    public var badge: String {
        switch self {
        case .default: return "DEFAULT"
        case .policyDefault, .policy: return "POLICY"
        case .global: return "GLOBAL"
        case .agent: return "AGENT"
        case .project, .projectAgent: return "PROJECT"
        case .run: return "RUN"
        }
    }
}
