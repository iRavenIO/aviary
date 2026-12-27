import Foundation

/// The one place the separator of run titles lives: "project name, separator,
/// agent name" (the project comes first). Where a design would use an em dash, it is replaced with a
/// middle dot. RunRow and the menu bar popover read this constant.
public enum RunTitle {
    /// The separator character alone.
    public static let separator = "\u{00B7}"

    /// "dutch-learning · Claude Code".
    public static func title(agent: String, project: String) -> String {
        "\(project) \(separator) \(agent)"
    }
}
