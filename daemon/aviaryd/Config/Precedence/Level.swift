import AviaryKit

/// One level of the precedence fold of spec 13.3, in its fixed order, later winning.
///
/// All six levels are kept in the type so the data model does not assume the first version's
/// scope. Version 1 feeds four of them: defaults, Global, Project and Run (amendment B13).
public enum ConfigLevel: String, Sendable, Hashable, CaseIterable, Codable, Comparable {
    /// 1. Built-in defaults: the Strict profile and the defaults of spec 13.4.
    case `default`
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

    /// The levels version 1 feeds, in fold order (amendment B13).
    public static let firstVersion: [ConfigLevel] = [.default, .global, .project, .run]

    /// The 1-based position in the fold order of spec 13.3.
    public var rank: Int {
        switch self {
        case .default: return 1
        case .global: return 2
        case .agent: return 3
        case .project: return 4
        case .projectAgent: return 5
        case .run: return 6
        }
    }

    /// Fold order: a level compares below every level that overrides it.
    public static func < (lhs: ConfigLevel, rhs: ConfigLevel) -> Bool { lhs.rank < rhs.rank }

    /// The column of the key table of spec 13.4 that says whether this level may set a key, or
    /// `nil` for the built-in defaults, which may set every key. Spec 13.4 counts
    /// `agents.<id>.run` under P.
    public var keyTableLevel: ConfigKeyInfo.Level? {
        switch self {
        case .default: return nil
        case .global: return .global
        case .agent: return .agent
        case .project, .projectAgent: return .project
        case .run: return .run
        }
    }

    /// The origin badge text of spec 4.6 (DEFAULT, GLOBAL, AGENT, PROJECT, RUN). Level 5 is
    /// written in the project's file, so it shows PROJECT.
    public var badge: String {
        switch self {
        case .default: return "DEFAULT"
        case .global: return "GLOBAL"
        case .agent: return "AGENT"
        case .project, .projectAgent: return "PROJECT"
        case .run: return "RUN"
        }
    }
}
